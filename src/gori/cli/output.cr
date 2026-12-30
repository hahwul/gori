require "json"
require "../store"
require "../display_columns"
require "../proxy/codec/http1"
require "../url"
require "../fuzz"
require "../miner"
require "../sequencer"
require "../discover"
require "../sitemap"
require "../probe/group"
require "../notes"
require "../issues_export" # Issues::Export.one_line
require "../export/curl"   # Export::Curl.fold_line?
require "../jwt"
require "../authorize/engine"
# `Serialize.redact_head` and the MCP row serializers — the redaction `gori mcp` applies.
# `cli/run/intercept.cr` already reaches for its `redact_head`/`redact_message_lines`: the
# layering contract gates CORE subsystems knowing about a surface, not surface ↔ surface.
require "../mcp/serialize"
require "../tui/screen" # Screen.display_width — the cell measure every column here pads against
require "../unicode_reveal"
require "../utf8"
require "../ascii_bytes"

module Gori
  module CLI
    # TUI-free output formatting and stream helpers shared by `gori run` and the
    # headless capture printer. The JSON shape here is the stable, documented script contract.
    module Output
      # Runs a bulk listing with `io` block-buffered. Crystal line-flushes a non-TTY STDOUT,
      # so a 100k-row listing into a pipe or file was 100k `write(2)`s. Flushed on the way out,
      # even on a raise, so nothing printed afterwards (a summary on STDERR) overtakes the rows;
      # a stream read live flushes on its own cadence inside the block (`gori run fuzz`).
      def self.bulk(io : IO::FileDescriptor = STDOUT, &)
        line_flush = io.flush_on_newline?
        io.flush_on_newline = false
        begin
          yield
        ensure
          io.flush_on_newline = line_flush
          io.flush
        end
      end

      # A scalar result is line-terminated for a terminal and byte-exact when piped.
      def self.write_value(io : IO, value : String, terminal : Bool) : Nil
        if terminal
          io.puts value
        else
          io.write(value.to_slice)
        end
      end

      # Raw byte output keeps its octets; a terminal gets a separating newline for readability.
      def self.write_value(io : IO, value : Bytes, terminal : Bool) : Nil
        io.write(value)
        io.puts if terminal && !value.empty? && value[-1] != 0x0A_u8
      end

      # One JSON object (one line, for JSON-Lines streams) describing a flow row.
      def self.flow_row_json(row : Store::FlowRow, request_head : Bytes? = nil,
                             columns : Array({String, String})? = nil,
                             *, include_sensitive : Bool = false,
                             columns_redacted : Bool = false) : String
        # Most rows already exceed the default builder twice. Bound the
        # initial reservation even for a very large, mostly redacted head.
        capacity = 512 + Math.min(request_head.try(&.size) || 0, 16 * 1024)
        json_safe(String.build(capacity) do |io|
          JSON.build(io) do |j|
            flow_row_fields(j, row, request_head, columns,
              include_sensitive: include_sensitive, columns_redacted: columns_redacted)
          end
        end)
      end

      private C1_ESCAPES = Array.new(32) { |i| "\\u00#{(0x80 + i).to_s(16)}" }

      # A JSON document for STDOUT, with U+0080–U+009F spelled `\u00XX`. `JSON::Builder` escapes
      # the ASCII controls only, and a terminal that honours 8-bit controls reads U+009B as CSI and
      # U+009D as OSC. JSON holds them inside strings only, so the parsed value is the same.
      # `Run.puts` applies it to every `--json` answer; a writer that takes an `io` calls it itself.
      def self.json_safe(json : String) : String
        bytes = json.to_slice
        at = c1_index(bytes, 0)
        return json unless at
        String.build(bytes.size + 16) do |io|
          from = 0
          while at
            io.write bytes[from, at - from]
            io << C1_ESCAPES[bytes[at + 1] - 0x80]
            from = at + 2
            at = c1_index(bytes, from)
          end
          io.write bytes[from..]
        end
      end

      # Where the next C1 control starts: 0xC2 0x80–0x9F in UTF-8.
      private def self.c1_index(bytes : Bytes, from : Int32) : Int32?
        while (i = bytes.index(0xc2_u8, from)) && i + 1 < bytes.size
          return i if 0x80_u8 <= bytes[i + 1] <= 0x9f_u8
          from = i + 1
        end
      end

      # Emits the flow-row fields into an open builder (reused by `show`, which
      # nests the row alongside the bodies).
      #
      # `request_head`, when given, adds the LISTING field: a compact `headers` object for the
      # request. It is opt-in and not part of the shared row shape: it needs bytes the row
      # projection deliberately does not carry, and MCP's `list_history` must not grow a
      # per-row header block — a model reading a 200-row feed would pay for it on every row.
      # `url` used to ride along with it; it is now on every row, because MCP's `flow_row`
      # carries it (#1560) and spec/cli/run/history_spec.cr pins the two key sets together.
      #
      # `include_sensitive` defaults to FALSE — an inventory row's `headers` block carries
      # Authorization/Cookie VALUES only when the caller asks for them (#1002). The default
      # is the fail-closed one because the parameter is threaded through existing call sites
      # that predate it, so a caller that never heard of the flag redacts.
      # `columns_redacted` says whether the CALLER already blanked a sensitive column value
      # (`DisplayColumns.sensitive?`, applied where the column descriptors are — see
      # `Run.row_columns`). It only feeds the marker: a `res:header:set-cookie` column can be
      # the sole redaction on a row whose REQUEST carried nothing sensitive, and the marker
      # has to be true for that row rather than only for the `headers` block's own hits.
      def self.flow_row_fields(j : JSON::Builder, row : Store::FlowRow,
                               request_head : Bytes? = nil,
                               columns : Array({String, String})? = nil,
                               *, include_sensitive : Bool = false,
                               columns_redacted : Bool = false) : Nil
        j.object do
          j.field "id", row.id
          j.field "created_at", row.created_at
          j.field "time", iso_time(row.created_at)
          # `created_at_iso` beside `time`, because the two surfaces named and rendered the
          # same instant differently: `time` is LOCAL at second precision (it drops the
          # sub-second micros `created_at` carries), while MCP's `flow_row` emits
          # `created_at_iso` in UTC at millisecond precision. A script correlating
          # `gori run history --format json` against `list_history` could not compare the two
          # as strings, and the CLI carried no RFC3339 field anywhere in the tree. Additive:
          # `time` keeps its exact spelling and value, so nothing reading it breaks.
          j.field "created_at_iso", Gori.iso_micros(row.created_at)
          # Wire-derived, every one of them — see `json_captured`.
          json_captured(j, "scheme", row.scheme)
          json_captured(j, "method", row.method)
          json_captured(j, "host", row.host)
          j.field "port", row.port
          json_captured(j, "target", row.target)
          # `FlowRow#url` — the ONE definition of a flow's absolute URL (default-port
          # elision, IPv6 bracketing, an absolute-form target passed through). A script
          # re-deriving it from scheme/host/port/target gets exactly those three cases
          # wrong, which is why the field exists at all.
          json_captured(j, "url", row.url)
          j.field "status", row.status
          j.field "state", row.state.label
          j.field "size", row.size
          j.field "response_size", row.response_size
          j.field "duration_us", row.duration_us
          j.field "ttfb_us", row.ttfb_us
          json_captured(j, "content_type", row.content_type)
          # Kept in lockstep with MCP::Serialize.flow_row (spec/cli/run/history_spec.cr pins
          # the two key sets against each other): a consumer of either feed has no other way
          # to tell a gori-authored stub response from one the origin actually sent (#511).
          j.field "short_circuited", row.short_circuited?
          # Edited at Intercept (#1378) — the stored request is the operator's, not the client's,
          # or the stored response is, not the origin's.
          j.field "intercept_edited", row.intercept_edited?
          # The Match&Replace rules that changed this flow (#1589), `[]` when none did.
          j.field "rewritten", row.rewritten? # an imported global rule is unnamed: [] then
          j.field "rewritten_by", row.rewritten_by || Store::RuleRef::NONE
          # Where this flow came from (`Gori::FlowSource`). Emitted on EVERY row, `null`
          # included, for `short_circuited`'s reason: a consumer has no other way to tell a
          # request gori sent from traffic the target's client produced, and an absent field
          # would read as "proxy" — which is exactly the guess the store refuses to make. null
          # means the flow predates the column, NOT that it came from the proxy.
          j.field("source") { (k = row.source) ? j.string(k.token) : j.null }
          # The surface and the originating session, only when there is one: a proxy capture
          # has no gori surface behind it, and most tools have no session id to point at. Same
          # field-presence discipline as `advisory`.
          row.source_surface.try { |sf| j.field "source_surface", sf.token }
          row.source_ref.try { |r| json_captured(j, "source_ref", r) }
          # The client tag its proxy credential named (`Gori::ClientTag`), only when there is one.
          row.client_tag.try { |t| j.field "client_tag", t }
          # What gori has to say about this flow that its bytes cannot (`FlowRow#advisory`):
          # a rule that structurally could not run on it, a request the ORIGIN invented in a
          # PUSH_PROMISE. Emitted only when there is one, so a script keying off field
          # presence is not broken by a field it never asked for — the same discipline
          # `Store::WsMessage#emit_shape_json` uses.
          if row.has_advisory?
            j.field("advisory") { j.array { row.each_advisory { |l| j.string(l.scrub) } } }
          end
          # Why an Error/Aborted flow failed (`FlowRow#error`), null on every other row (#1680).
          json_captured(j, "error", row.error)
          redacted = false
          if head = request_head
            j.field("headers") { redacted = request_headers_json(j, head, include_sensitive) }
          end
          # `sensitive_headers_redacted` only when a value ACTUALLY was — the same
          # field-presence discipline `advisory`, `headers` and `columns` keep here, and the
          # reason it matters more on this feed than on a detail object: a `false` on every row
          # of a JSON-Lines stream is a per-row cost for a fact about the invocation.
          #
          # OUTSIDE the head block, because a redacted COLUMN is a redaction whether or not
          # this row has a request head to show (a Pending capture has none).
          j.field "sensitive_headers_redacted", true if redacted || columns_redacted
          # User-defined History columns (#819), when the caller asked for any. Emitted only
          # then, so a script keying off field presence is not broken by a field it never asked
          # for — the same discipline `advisory` and `headers` keep here.
          j.field("columns") { columns_json(j, columns) } if columns && !columns.empty?
        end
      end

      # `label → value`, and label → ARRAY of values where two columns share a label. Two
      # columns MAY legitimately share one (the same header off the request and off the
      # response is a comparison, not a mistake), and a plain last-wins object would drop the
      # half the operator defined first. Same fold, and the same reasoning, as
      # `request_headers_json` below — the label is matched exactly, not case-insensitively,
      # because unlike a header name it is operator text with no RFC folding it.
      private def self.columns_json(j : JSON::Builder, columns : Array({String, String})) : Nil
        j.object do
          DisplayColumns.fold_by_label(columns).each do |(label, values)|
            # `scrub` on the KEY as well as the value. `DisplayColumns.parse_spec` already
            # scrubs a label off ARGV, and a stored label comes from a TextField — this is the
            # backstop that makes the emitter safe on its own, since a raw key that is not valid
            # UTF-8 poisons the whole document rather than its own row. Not `term_safe`: its
            # badges are a terminal projection, and a JSON string carries NBSP/ZWSP/bidi as-is
            # (see `json_captured`).
            key = label.scrub
            if values.size == 1
              j.field key, values.first.scrub
            else
              j.field(key) { j.array { values.each { |v| j.string(v.scrub) } } }
            end
          end
        end
      end

      # The request's headers as one compact object: name → value, and name → ARRAY of values
      # where the message repeated a name. Bodies are deliberately absent — `gori run show`
      # is where a body belongs, and a listing that inlined them would be unreadable and
      # unbounded.
      #
      # Wire NAMES, wire ORDER, original casing — `Codec::Http1.parse_request_head` is the
      # same parse the HAR writer uses, so the two exports agree about what this message's
      # header block was. Duplicates become an array rather than last-wins because the
      # duplicates are frequently the point (two `Set-Cookie`-shaped request headers, a
      # split `Cookie`, a header a proxy appended), and collapsing them would hide exactly
      # the traffic an operator greps this feed for.
      #
      # A duplicate name that differs only in CASE is one JSON key (`Accept` and `accept` are
      # the same field, RFC 9110 §5.1) and folds into the same array; the FIRST spelling seen
      # is the key, so the object reads like the wire it came from.
      #
      # Authorization/Cookie/Set-Cookie/API-key VALUES are masked (`Redact.mask`) unless the caller
      # passed `include_sensitive` (#1002): this block rides along on an INVENTORY row, so a
      # `gori run history --format json` run to answer "what did I capture?" was placing
      # session material in whatever log or agent transcript read the listing. Redacted per
      # NAME rather than by running `Serialize.redact_head` over the bytes and re-parsing:
      # the stored octets are canonical and this object is a derived projection of them, so
      # the projection is what filters — re-parsing a head nothing ever sent inverts that.
      # `Redact.sensitive_header?` is the ONE predicate (same list `redact_head` and every
      # redacting MCP tool use); a second copy here is a second answer, and the wrong answer
      # prints a secret. Redaction keys off the DOWNCASED name, not the emitted key, because
      # the fold emits the first spelling seen — `COOKIE:` has to redact too.
      #
      # A repeated sensitive name stays an ARRAY of masks, one per occurrence: the
      # count is the shape of the message (a split `Cookie`), not the secret, and collapsing
      # it would make the redacted listing disagree with the unredacted one about what the
      # wire held. Returns whether anything was redacted, for the row's marker field.
      private def self.request_headers_json(j : JSON::Builder, head : Bytes,
                                            include_sensitive : Bool) : Bool
        # Insertion-ordered, keyed case-insensitively: Hash keeps insertion order in Crystal,
        # so one pass gives both wire order and the fold.
        by_key = {} of String => {String, Array(String)}
        # The field the next obs-fold continuation belongs to.
        last_key : String? = nil
        Proxy::Codec::Http1.parse_request_head(head).headers.each do |h|
          # Is this parsed header name actually an obs-fold CONTINUATION of the field before it?
          #
          # A field line beginning with SP or HTAB is a continuation by definition (RFC 9110 §5.2,
          # RFC 7230 §3.2.4), and `Codec::Http1.parse_headers` has no fold handling at all: it
          # splits every colon-bearing line into name/value, so
          # `Cookie: sid=X` + `\r\n redirect=https://x/?tok=T` arrived here as a SECOND header
          # literally named `" redirect=https"` with value `"//x/?tok=T"`. That invented field was
          # not sensitive by name, so its value printed in the clear beside the `Cookie: [REDACTED]`
          # it was part of — and redacting only the VALUE would not have been enough either,
          # because the split put `redirect=https` in the KEY. `Serialize.redact_head` states the
          # rule this path was missing: "An obs-fold continuation of a sensitive field is
          # sensitive too."
          #
          # `name` is unstripped here (parse_headers takes the bytes before the colon verbatim), so
          # leading whitespace appears if and only if the LINE had it — the signal is exact.
          if Gori::Export::Curl.fold_line?(h.name)
            fold_into(by_key, last_key, h)
            next
          end
          key = h.name.downcase
          last_key = key
          if bucket = by_key[key]?
            bucket[1] << h.value
          else
            by_key[key] = {h.name, [h.value]}
          end
        end
        redacted = false
        j.object do
          by_key.each_value do |(name, values)|
            # The redaction decision is per NAME and the single/array split is per VALUE
            # COUNT, so hoisting the first above the second is what keeps this two branches
            # instead of the four an inline test produced — the emit was written twice with
            # only the value expression differing.
            #
            # The predicate, not a lookup in its list: it also strips, and `Cookie : x` is a
            # credential whose name was captured with the space.
            sensitive = !include_sensitive && Redact.sensitive_header?(name)
            redacted ||= sensitive
            if values.size == 1
              j.field Utf8.subject(name), sensitive ? Redact.mask(values[0]) : Utf8.subject(values[0])
            else
              j.field(Utf8.subject(name)) { j.array { values.each { |v| j.string(sensitive ? Redact.mask(v) : Utf8.subject(v)) } } }
            end
          end
        end
        redacted
      end

      # Join a continuation into the field it continues, per RFC 7230 §3.2.4 (the fold becomes
      # one SP), instead of emitting it as a field of its own. The colon the parser cut on is
      # put back, because it was value bytes.
      #
      # This closes the colon-bearing case, which is the one that LEAKED — a colonless
      # continuation never reaches here at all (`parse_headers` keeps only lines with a colon),
      # so it stays silently dropped from this projection exactly as before. That is a fidelity
      # gap, not a disclosure: `--include-sensitive` under-reports such a fold, and the
      # byte-exact channel for it is `gori run show --format raw`. Closing it properly means
      # teaching the CODEC about obs-fold, which is a change to the canonical parse and not to
      # a listing.
      #
      # Dropped when there is nothing to continue: a head whose first field line is a
      # continuation is malformed, and inventing a field to hang it on is the bug above.
      private def self.fold_into(by_key : Hash(String, {String, Array(String)}), last_key : String?,
                                 h : Proxy::Codec::Header) : Nil
        return unless lk = last_key
        return unless bucket = by_key[lk]?.try(&.[1])
        bucket[-1] = "#{bucket[-1]} #{h.name.strip}:#{h.value}"
      end

      # Emit `name` carrying a CAPTURED string, scrubbed to U+FFFD. The JSON counterpart of
      # `term_safe`, and the ONE seam every wire-derived string field on this surface goes
      # through — the point being that a field added later cannot be added unscrubbed.
      #
      # `JSON::Builder#string` escapes JSON metacharacters but writes raw bytes through, and
      # a captured host / path / header / body-derived value can be invalid UTF-8 without
      # carrying a single control byte (`term_safe`'s doc names the hazard). One such byte
      # makes the WHOLE document invalid, not just its own field: `python3 json.loads` fails
      # outright with UnicodeDecodeError, and in a JSON-Lines stream every later line is lost
      # with it. This was fixed field-by-field as each instance was found — fuzz `payloads`,
      # every sitemap label, `grpc_message` in three emitters — while `flow_row_fields`, the
      # discover rows, `sequence_sample_json` and the `error` fields kept emitting raw. `MCP::Serialize.text` is the same decision on the agent
      # surface; this is its name here.
      #
      # NOT `term_safe`: control bytes are legitimate content in a JSON string, so replacing them
      # with '·' would corrupt a value a script is meant to read. Only the invalid-UTF-8 half
      # applies; the terminal's half is the escaping (the builder's for ASCII, `json_safe`'s for
      # U+0080–U+009F).
      #
      # Scope is WIRE-DERIVED values. Operator-authored config that happens to be a string —
      # a rule's name/host, a project name, an OAST provider host, a saved repeater's
      # target/name — deliberately stays raw here, because MCP emits those raw too
      # (`tools/rules.cr`, `tools/repeater.cr`) and matching it is the point. Scrub where the
      # bytes came off a socket; leave alone where the two surfaces already agree.
      def self.json_captured(j : JSON::Builder, name : String, s : String?) : Nil
        j.field name, s.try { |value| Utf8.subject(value) }
      end

      # Make hidden/control codepoints in an untrusted CAPTURED string visible before it is
      # printed to a live terminal. A malicious client can embed ANSI/OSC escape sequences
      # in its request line (method / host / target), which `puts` would otherwise inject
      # verbatim into the operator's terminal (and re-inject on every later view). Named
      # badges keep the byte's identity visible while preventing terminal control handling.
      #
      # Also scrubs invalid UTF-8 first: a captured host/path is raw bytes off the wire
      # (see Sitemap.template_class's comment) and can be invalid UTF-8 without containing
      # a single control byte, which JSON::Builder does NOT validate — the sitemap JSON/text/
      # paths exports all route through this, so an unscrubbed value here reaches STDOUT as
      # invalid UTF-8. Printable ASCII already satisfies both checks.
      def self.term_safe(s : String) : String
        return s if AsciiBytes.printable?(s.to_slice)
        s = Utf8.subject(s)
        UnicodeReveal.visible(s) || s
      end

      # One line of untrusted text for a text listing: `Issues::Export.one_line` folds its
      # control runs to spaces, and `term_safe` then badges what that leaves alone (bidi and
      # format controls such as U+202E, which can spoof the line).
      def self.term_line(s : String) : String
        # A printable ASCII line needs only the same outer trim as
        # Markdown.one_line. Skip a second full scan in term_safe.
        return s.strip if AsciiBytes.printable?(s.to_slice)
        term_safe(Issues::Export.one_line(s))
      end

      # Like `term_safe` but preserves line breaks, so a captured multi-line head/body keeps
      # its layout while tabs, ANSI/OSC/CSI escapes and other hidden controls get named badges. Use
      # for captured text written to a live terminal (the `show`/`repeater` text views).
      # `--format raw` stays the exact-bytes path for scripts/redirection.
      #
      # CRLF is ONE grapheme cluster (UAX #29 GB3), so it never equals "\n" here — matching
      # only "\n" badged every CRLF head as `⟨CR⟩⟨LF⟩` and printed it on one line. CRLF is
      # the HTTP line ending, so it renders as a plain break; a lone CR keeps its badge.
      def self.term_safe_multiline(s : String) : String
        if AsciiBytes.ascii_only?(s.to_slice)
          return UnicodeReveal.ascii_visible(s, multiline: true) || s
        end
        s = Utf8.subject(s)
        return s unless s.each_char.any? { |c| c != '\n' && !UnicodeReveal.label(c.ord).nil? }
        String.build(Math.min(s.bytesize, 64 * 1024)) do |io|
          offset = 0
          s.each_grapheme do |glyph|
            # The input is valid UTF-8 here. A single visible scalar needs
            # no temporary String or contextual badge checks.
            if glyph.size == 1 && plain_scalar?(s, offset)
              io << glyph
            elsif glyph.bytesize == 2 && s.byte_at(offset) == 13
              io << '\n'
            else
              UnicodeReveal.append_glyph(io, glyph.to_s)
            end
            offset += glyph.bytesize
          end
        end
      end

      private def self.plain_scalar?(s : String, offset : Int32) : Bool
        byte = s.byte_at(offset)
        return byte == 10 || 32 <= byte < 127 if byte < 128
        UnicodeReveal.label(Char::Reader.new(s, offset).current_char.ord).nil?
      end

      # Build the same authority and path as FlowRow#url directly. The listing
      # has already printed the scheme in its own column. Keep non-default
      # ports and IPv6 brackets even when displaying an origin-form target.
      #
      # An absolute-form target keeps its scheme, exactly as before: it is the request line the
      # client wrote (`GET HTTP://host/x` — RFC 3986 §3.1 makes the scheme case-insensitive, so
      # the old `target.starts_with?("http")` test let it double into
      # `127.0.0.1HTTP://127.0.0.1:19594/upper`), and rewriting the operator's own bytes to
      # match the column beside them would be a different lie.
      private def self.flow_location(row : Store::FlowRow) : String
        return row.target if Store::FlowRow.absolute_form?(row.target)
        "#{Gori::Url.authority(row.scheme, row.host, row.port)}#{Gori::Url.url_path(row.target)}"
      end

      # How many TERMINAL CELLS a value occupies — the measure every column in this file pads
      # against, and the one the TUI has always drawn with (`Screen.display_width`).
      #
      # `String#size` counts CODEPOINTS, and a listing padded with it under-counts a CJK or
      # emoji name by one column per wide character: `gori run repeater list` printed
      # `주문 조회 재전송` in a 20-column cell and put seven spaces too many after it, stepping
      # the `→ target` column of that ONE row out of line. The TUI's History list, laid out
      # from the same data, is exactly aligned — so this was a surface divergence, not a
      # missing feature. `gori settings import` already measured this way; this is that
      # measure given one home for the whole surface.
      #
      # `Tui::Screen` is a surface reaching into another surface, which the layering contract
      # allows (it gates CORE subsystems, not `cli/` ↔ `tui/`), and `display_width` is a pure
      # function of a String — no terminal, no state.
      def self.cell_width(s : String) : Int32
        Tui::Screen.display_width(s)
      end

      # `String#ljust` measured in cells: the value, then the spaces it owes the column.
      def self.pad(s : String, width : Int32) : String
        cells = cell_width(s)
        return s if cells >= width
        # The missing cells are spaces, each exactly one codepoint.
        s.ljust(s.size + (width - cells))
      end

      # A padded cell that is never flush against the one after it. `pad(n)` alone guarantees
      # a separator only while the value is NARROWER than the column: an HTTP method is an RFC
      # 9110 token of any length, and at exactly 7 characters — `OPTIONS` and `CONNECT`, both
      # registered and both routine (CORS preflight, tunnels) — the pad produced zero spaces
      # and the row read `OPTIONShttps`, which neither an operator nor a script can split.
      # The value stays WHOLE and the column grows by the one space it owes: unlike the TUI's
      # fixed 8-cell clamp, a CLI listing has no geometry to defend, and truncating `PROPFIND`
      # to buy a gap would lose information a script is reading this line for.
      def self.pad_cell(s : String, width : Int32) : String
        # Measured ONCE: the branch and the pad both need the width, and a grapheme walk over a
        # non-ASCII value is not free on a row loop that runs per listing line.
        cells = cell_width(s)
        s.ljust(s.size + (cells < width ? width - cells : 1))
      end

      private def self.append_cell(io : String::Builder, s : String, width : Int32) : Nil
        w = cell_width(s)
        io << s
        (w < width ? width - w : 1).times { io << ' ' }
      end

      # "#42  GET   https  example.com:443/users  200  1.2kB  3ms  [Complete]"
      # Columns are padded for scannability; status/state make capture progress legible.
      def self.flow_row_text(row : Store::FlowRow, columns : Array({String, String})? = nil) : String
        String.build(64 + Math.min(row.target.bytesize, 4096)) do |io|
          # The prefix is ASCII, so the builder already knows its cell width.
          io << '#' << row.id
          Math.max(7 - io.bytesize, 1).times { io << ' ' }
          append_cell(io, term_safe(row.method), 7)
          scheme = term_safe(row.scheme)
          io << scheme
          (6 - scheme.size).times { io << ' ' }
          io << term_safe(flow_location(row))
          io << "  -> " << (row.status || "—")
          io << "  "
          append_size(io, row.size)
          if us = row.duration_us
            io << ' '
            append_us(io, us)
          end
          # Never silently: a text-mode reader scanning this list would otherwise take a
          # stub for traffic the server produced.
          # With WHICH rule answered, when the flow recorded it (#1237) — the rule may since have
          # been edited or deleted, and this is the only place a list reader would learn it.
          if row.short_circuited?
            io << "  [stub"
            row.source_ref.try { |r| io << " · " << term_safe(r) unless r.empty? }
            io << ']'
          end
          io << "  [edited]" if row.intercept_edited?
          row.rewritten_by.try { |refs| io << "  [rewritten"; refs.each { |r| io << ' ' << r }; io << ']' }
          # Same reasoning again, one axis over: a row gori itself put on the wire must not
          # scan as traffic the target's client produced. Only when it IS one — a proxy
          # capture is the norm, and a chip on every row teaches nothing. The lowercase token
          # is the `src:` value, so a reader can paste it straight into a query.
          row.source.try { |k| io << "  [" << k.token << ']' unless k.proxy? }
          # The client tag its proxy credential named — the `client:` value, pasteable as is.
          row.client_tag.try { |t| io << "  [client " << term_safe(t) << ']' }
          # Same reasoning as [stub] one line up: a text-mode reader scanning a list must be
          # able to SEE that gori has something to say about a row. The chip is a pointer —
          # `gori run show <id>` prints the sentences.
          io << "  [!]" if row.has_advisory?
          io << "  [" << row.state << ']' unless row.state.complete?
          # User-defined columns (#819) last, after everything the row already said about
          # itself. `label=value` and not a padded cell: this listing has no header row, so a
          # bare column of values would be unreadable — and EVERY column is printed, empty ones
          # included, because "the descriptor found nothing here" is an answer a reader
          # comparing rows needs to see rather than infer from a missing field.
          columns.try &.each { |(label, value)| io << "  " << term_safe(label) << '=' << term_safe(value) }
        end
      end

      # --- fuzz result rows ---------------------------------------------------

      # One spelling for both surfaces: the MCP `fuzz_results` row. `flow_id` is the History
      # flow `--record-history` wrote this row to; absent when nothing was recorded.
      # `include_sensitive`: the operator named every extractor on their own command line.
      def self.fuzz_row_json(r : Fuzz::Result, flow_id : Int64? = nil) : String
        JSON.build { |j| MCP::Serialize.fuzz_result(j, r, flow_id, include_sensitive: true) }
      end

      # Incremental `--format json` writer. The opening bracket is emitted immediately and
      # every row is appended as one already-valid JSON object, so a large fuzz run retains no
      # Result array merely to produce an array on stdout. Owners close it from ensure: an
      # interrupted or exceptional run is therefore still a valid JSON prefix array (`[]` when
      # no row completed), rather than a missing document or a dangling `[...,` fragment.
      #
      # Rows go out in INDEX order (#1386), not in the order concurrent workers finished them —
      # a script diffing two runs, or reading row N as payload N, needs the array to be stable.
      # A row that finishes ahead of a lower index is HELD until that index is settled, and
      # `skip` settles an index whose row is not printed (a plain non-match), so the buffer is
      # only ever the out-of-order window the concurrency allows, never the run. The job
      # indices are the generator's own 0-based counter; one that never arrives (a stopped run,
      # a job the engine's worker rescue dropped without a ResultEvent) would hold everything
      # after it, so the buffer is BOUNDED: past `MAX_HELD` rows the lowest are written and the
      # cursor skips the gap, keeping memory at the window whatever the run size. A row for a
      # skipped index that turns up later is written where it lands.
      class FuzzArrayStream
        @first = true
        @closed = false
        @next = 0_i64
        # Settled indices at or past `@next`, with their encoded rows (empty = settled, not shown).
        @held = {} of Int64 => Array(String)

        # Far wider than any concurrency window (a run's workers hold at most a few hundred
        # indices open at once), so it only ever engages when an index will never settle.
        MAX_HELD = 4096

        # `prefix` opens an envelope around the array (`{"results":`), which `close`'s `suffix`
        # finishes; `fuzz save --json` uses it to return the saved run's id (#1682).
        def initialize(@io : IO,
                       @encoder : Proc(Fuzz::Result, String) = ->(result : Fuzz::Result) { Output.fuzz_row_json(result) },
                       prefix : String = "")
          @io << prefix << '['
          @io.flush
        end

        def append(result : Fuzz::Result, flow_id : Int64? = nil) : Nil
          raise IO::Error.new("fuzz JSON array is already closed") if @closed
          # Build a complete JSON value before emitting its separator. If encoding raises, close
          # can still terminate the previous valid prefix rather than producing `[...,]`.
          encoded = flow_id ? Output.fuzz_row_json(result, flow_id) : @encoder.call(result)
          settle(result.index, encoded)
        end

        # `result.index` finished without a row to print.
        def skip(index : Int64) : Nil
          return if @closed
          settle(index, nil)
        end

        def close(suffix : String = "") : Nil
          return if @closed
          @held.keys.sort!.each { |i| @held[i].each { |row| write(row) } }
          @held.clear
          @io << ']' << suffix << '\n'
          @io.flush
          @closed = true
        end

        private def settle(index : Int64, encoded : String?) : Nil
          # An index already past the cursor (a duplicate) has nothing to wait for.
          if index < @next
            write(encoded) if encoded
            return
          end
          rows = (@held[index] ||= [] of String)
          rows << encoded if encoded
          drain
          if @held.size > MAX_HELD
            @next = @held.keys.min
            drain
          end
        end

        private def drain : Nil
          while ready = @held.delete(@next)
            ready.each { |row| write(row) }
            @next += 1
          end
        end

        private def write(encoded : String) : Nil
          @io << ',' unless @first
          @io << Output.json_safe(encoded)
          @io.flush
          @first = false
        end
      end

      # --- miner finding rows -------------------------------------------------

      def self.mine_row_json(f : Miner::Finding) : String
        JSON.build { |j| MCP::Serialize.mine_finding(j, f) }
      end

      def self.mine_array_json(findings : Array(Miner::Finding)) : String
        JSON.build { |j| j.array { findings.each { |f| MCP::Serialize.mine_finding(j, f) } } }
      end

      # "[+] debug                 query    · length"
      #
      # `term_safe` on the two dynamic fields, the same one-line seam the fuzz row below
      # states its reason for: the NAME is a line of the operator's own parameter wordlist
      # (nothing scrubs one on the way in), and the grpc-message is a header value the ORIGIN
      # chose. Either can carry CR/LF or an ANSI/OSC sequence that rewrites the surrounding
      # row — and a scrubbed name is also the one this cell can measure, since a control byte
      # is zero cells wide and would pad the column past its width.
      def self.mine_row_text(f : Miner::Finding) : String
        String.build do |io|
          io << (f.confidence.confirmed? ? "[+] " : "[?] ")
          io << pad(term_safe(f.label), 24)
          io << "  " << f.location.label.ljust(9)
          io << "· " << f.evidence.label
          if gs = f.grpc_status
            io << "  grpc " << gs << ' ' << Proxy::H2::Grpc.status_name(gs)
            (msg = f.grpc_message) && (io << " · " << term_safe(msg))
          end
        end
      end

      # --- jwt workbench (decode / re-sign / attack payloads) -----------------
      # JSON shapes live in the engine (jwt/present.cr) so `gori run jwt` and the MCP
      # jwt_* tools stay byte-identical; the text formatter below is CLI-only.

      # "[none]     alg=none            unsigned; accepted if …"
      # The `✓` marks the row that is no longer a probe: its dictionary key reproduces the
      # INPUT token's own signature, so the server's HMAC key is that one (`Jwt::Attack#verified`).
      # In the category column, where a reader scanning the left edge for a family meets it,
      # and ASCII-safe on a terminal that cannot draw it is not a concern the rest of this file
      # has either.
      def self.jwt_attack_text(a : Jwt::Attack) : String
        String.build do |io|
          io << "[" << a.category << "]"
          io << " " * {12 - a.category.size - 2, 1}.max
          io << pad(a.name, 24) << "  " << (a.verified ? "✓ " : "") << a.note << "\n"
          io << "  " << a.token
        end
      end

      # --- sequencer samples (jsonl stream) -----------------------------------

      def self.sequence_sample_json(s : Sequencer::Sample) : String
        JSON.build do |j|
          j.object do
            j.field "index", s.index
            j.field "status", s.status
            # Extracted from the RESPONSE by the token descriptor — origin bytes by
            # construction, exactly like the fuzzer's `extracted`. This emitter is a JSONL
            # STREAM, so one invalid byte does not just break its own line: a reader that
            # stops at the first parse error loses every sample after it. There is no MCP
            # counterpart to compare against (`sequence_results` returns only the report),
            # which is why this one went unnoticed longest.
            json_captured(j, "token", s.token)
            j.field "length", s.length
            json_captured(j, "error", s.error)
            # The gRPC CALL's outcome. `status` above is 200 for every gRPC response, so
            # without these a collection against a target denying every call read as healthy.
            # Emitted only when the response actually carried them, so a non-gRPC sample's
            # JSON line is unchanged. `.scrub`: `grpc-message` is origin-chosen text.
            if gs = s.grpc_status
              j.field "grpc_status", gs
              j.field "grpc_status_name", Proxy::H2::Grpc.status_name(gs)
            end
            if gm = s.grpc_message
              j.field "grpc_message", gm.scrub
            end
          end
        end
      end

      # --- discover findings --------------------------------------------------

      def self.discover_row_json(f : Discover::Finding) : String
        JSON.build { |j| MCP::Serialize.discover_finding(j, f) }
      end

      def self.discover_array_json(findings : Array(Discover::Finding)) : String
        JSON.build { |j| j.array { findings.each { |f| MCP::Serialize.discover_finding(j, f) } } }
      end

      # "200  GET  http://h/admin  (bruteforced 0.92)"
      def self.discover_row_text(f : Discover::Finding) : String
        String.build do |io|
          io << (f.status.try(&.to_s.ljust(3)) || "---")
          io << "  " << f.method.ljust(4)
          io << " " << term_safe(f.url) # page-authored href: C1/bidi controls survive encode_unsafe
          io << "  (" << f.source.label << " " << f.confidence.round(2) << ")"
        end
      end

      # --- probe scan issues --------------------------------------------------

      # `Probe.group_json` is the shared field shape (also used by the MCP probe_scan tool).
      def self.probe_array_json(groups : Array(Probe::Group)) : String
        JSON.build { |j| j.array { groups.each { |g| Probe.group_json(j, g) } } }
      end

      # "[high]      secret_in_url             api.test   ×3   CWE-598   token"
      # plus an indented representative affected URL ("(+N more)" when capped).
      #
      # The CWE goes BEFORE the evidence, not after: evidence is the one variable-width field
      # here (an accumulating code's is a whole ", "-joined list), so appending after it would
      # push the id off the right of a terminal on exactly the findings that have the most to
      # say. An unmapped code (tech_*, jwt_in_*, custom_*) contributes nothing — see Probe::CWE.
      def self.probe_group_text(g : Probe::Group) : String
        String.build do |io|
          io << "[#{g.severity.label}]".ljust(11)
          io << term_safe(g.code).ljust(28)
          io << "  " << term_safe(g.host)
          io << "  ×" << g.hit_count
          if cwe = Probe.cwe_id(g.code)
            io << "  " << cwe
          end
          if ev = g.evidence
            io << "  " << term_safe(ev)
          end
          if first = g.affected.first?
            io << "\n    " << term_safe(first)
            more = g.affected.size - 1
            io << " (+#{more} more)" if more > 0
          end
        end
      end

      # --- persisted probe findings (triage) ----------------------------------

      def self.probe_issue_array_json(issues : Array(Store::ProbeIssue)) : String
        JSON.build { |j| j.array { issues.each { |i| Probe.issue_json(j, i) } } }
      end

      # "12   [high]      secret_in_url   api.test   ×3   open   CWE-598   token"
      # Leads with the id, because every triage subcommand addresses a finding by it. CWE sits
      # ahead of the variable-width evidence for the same reason as probe_group_text.
      def self.probe_issue_text(i : Store::ProbeIssue) : String
        String.build do |io|
          io << i.id.to_s.ljust(5)
          io << "[#{i.severity.label}]".ljust(11)
          io << term_safe(i.code).ljust(28)
          io << "  " << term_safe(i.host)
          io << "  ×" << i.hit_count
          io << "  " << i.status.label
          if cwe = Probe.cwe_id(i.code)
            io << "  " << cwe
          end
          if ev = i.evidence
            io << "  " << term_safe(ev)
          end
        end
      end

      # `probe show`: the list row, then what the row has no width for.
      def self.probe_issue_detail_text(i : Store::ProbeIssue) : String
        String.build do |io|
          io << "##{i.id} [#{i.severity.label}] " << term_safe(i.title) << " — " << term_safe(i.host) << '\n'
          io << term_safe(i.code) << " · " << term_safe(i.category) << " · " << i.status.label << " · ×" << i.hit_count
          Probe.cwe(i.code).try { |(n, name)| io << " · CWE-" << n << ' ' << name }
          i.evidence.try { |ev| io << "\n\nevidence  " << term_safe(ev) }
          io << "\n\nseen at"
          i.affected.each { |url| io << "\n  " << term_safe(url) }
          io << "\n  (the list stops at #{Store::PROBE_AFFECTED_CAP})" if i.affected.size >= Store::PROBE_AFFECTED_CAP
          Probe.remediation(i.code).presence.try { |fix| io << "\n\nfix  " << fix }
          io << '\n'
          i.proof_flow_id.try { |f| io << "\nproof     flow #" << f << " — the request that proved it (gori run show " << f << ')' }
          i.sample_flow_id.try { |f| io << "\nseen in   flow #" << f << " (gori run show " << f << ')' }
          i.sample_repeater_id.try { |r| io << "\nseen in   repeater #" << r << " (gori run repeater show " << r << ')' }
        end.rstrip
      end

      # --- DOM events ---------------------------------------------------------

      # "#12  innerHTML  hash:name  Hi <b>gx7q</b>  app.js:4:58  https://app.test/profile  ×3"
      def self.dom_event_text(e : Store::DomEvent) : String
        from, width, value = e.kind.sink? ? {e.source.presence || "—", 18, e.value} : {e.origin.presence || "no message yet", 32, e.message}
        String.build do |io|
          io << pad_cell("##{e.id}", 7) << pad_cell(term_line(e.name), 20) << pad_cell(term_line(from), width)
          io << pad_cell(dom_clip(value, 40), 42) << pad_cell(term_line(e.place.presence || "—"), 22) << term_line(e.page) << "  ×" << e.hits
        end
      end

      def self.dom_event_detail_text(e : Store::DomEvent, page_flow : Int64?, script_flow : Int64?) : String
        String.build do |io|
          io << "##{e.id} " << term_line(e.name) << "  ×" << e.hits << "  last seen " << LocalTime.format(e.last_at, "%Y-%m-%d %H:%M:%S") << '\n'
          if e.kind.sink?
            io << "\nfrom      " << term_line(e.source.presence || "nothing the page received")
          else
            io << "\nmessage   " << term_line(e.origin.presence || "none yet")
          end
          io << "\npage      " << term_line(e.page_url) << dom_flow(page_flow)
          io << "\nscript    " << term_line(e.location.presence || "not named") << dom_flow(script_flow)
          e.frames.each_with_index do |f, i|
            io << (i == 0 ? "\nstack     " : "\n          ") << term_line(f.function.presence || "(anonymous)") << "  " << term_line("#{f.url}:#{f.line}:#{f.column}")
          end
          shown = e.value.size < e.value_size ? " (#{e.value.size} of #{e.value_size} characters, around the match)" : ""
          io << "\n\n" << (e.kind.sink? ? "value#{shown}" : "handler") << '\n' << term_safe_multiline(e.value)
          io << "\n\nlast message\n" << term_safe_multiline(e.message) unless e.message.empty?
        end
      end

      private def self.dom_clip(text : String, cells : Int32) : String
        line = term_line(text[0, cells * 2])
        line.size > cells ? "#{line[0, cells - 1]}…" : line
      end

      private def self.dom_flow(id : Int64?) : String
        id ? "  flow ##{id} (gori run show #{id})" : ""
      end

      # --- scan rule catalog --------------------------------------------------

      # "[on ] passive  secret_in_url    Secret in URL          infoleak"
      # A disabled rule reads "[off]" so the state is scannable down the left edge.
      def self.probe_rule_text(e : Probe::RuleCatalog::Entry) : String
        String.build do |io|
          io << (e.enabled ? "[on ] " : "[off] ")
          io << e.kind.ljust(8)
          io << pad(term_safe(e.id), 26)
          io << "  " << pad(term_safe(e.name), 30)
          io << "  " << e.category
          if est = e.estimate
            io << " · " << est
          end
          if e.kind == "custom"
            io << " · " << (e.scope == "global" ? "GLOBAL" : "PROJECT")
            io << " · " << term_safe("#{e.side}/#{e.region} · #{e.match_kind}")
          end
        end
      end

      # Named, because not every row printed is a match: a re-sent, truncated or errored row
      # is shown too, and `fuzz show` lists a saved run's every row. `flow_id` is the History
      # flow `--record-history` wrote the row to.
      private def self.fuzz_row_marks(io : IO, r : Fuzz::Result, flow_id : Int64?) : Nil
        io << "  matched" if r.matched?
        io << "  stop-hit" if r.stop_hit?
        io << "  flow #" << flow_id if flow_id
      end

      # "#12    " and, in a grouped race, the group the row went out in: "#12    g3   ".
      private def self.fuzz_row_id(io : IO, r : Fuzz::Result) : Nil
        io << '#' << r.index.to_s.ljust(6)
        r.group.try { |g| io << 'g' << g.to_s.ljust(5) }
      end

      # "#0     admin                 200   1.2kB     142w    31ms"
      def self.fuzz_row_text(r : Fuzz::Result, flow_id : Int64? = nil) : String
        String.build do |io|
          fuzz_row_id(io, r)
          # ONE one-line terminal-safety seam for every dynamic fuzz-row string below. Payloads
          # come from operator wordlists and the other fields come from remote responses/errors;
          # either can carry CR/LF or ANSI/OSC controls that would rewrite the surrounding row.
          io << pad(term_safe(r.payloads.join(", ")), 24)
          io << "  " << (r.status.try(&.to_s) || (r.error ? "ERR" : "—")).ljust(4)
          io << "  " << human_size(r.length).ljust(8)
          io << "  " << "#{r.words}w".ljust(7)
          io << "  " << human_us(r.duration_us)
          # For a gRPC target the 200 to the left is a constant; THIS is the call's outcome.
          # Only rendered when the response carried it, so a non-gRPC row is unchanged.
          if gs = r.grpc_status
            io << "  grpc " << gs << ' ' << Proxy::H2::Grpc.status_name(gs)
            if message = r.grpc_message
              io << " · " << term_safe(message)
            end
          end
          fuzz_row_ws(io, r)
          fuzz_row_extracts(io, r)
          fuzz_row_marks(io, r, flow_id)
          # Before the error text, because it qualifies the SEND rather than the response: this
          # request went out twice (see `Fuzz::Result#retried?`).
          io << "  re-sent" if r.retried?
          # A CONFIG-retry re-send (`--retries`), with its count — DISTINCT from the keep-alive
          # `re-sent` above. Beside it because both qualify the SEND, not the response.
          io << "  re-sent (" << r.resent_count << "×)" if r.resent?
          if error = r.error
            io << "  " << term_safe(error)
          end
          # The transform declared for this payload did not run; the payload went out raw.
          if chain_error = r.chain_error
            io << "  ⚠ " << term_safe(chain_error)
          end
          # A trailing clause when the captured response was cut short, with the SAME three-way
          # sentence the Repeater appends (`Run.incomplete_reason`) so `length`/`words` above are
          # not read as the whole response.
          if r.incomplete?
            io << "  " << Run.incomplete_reason(Repeater::Result.new(Bytes.new(0), r.body, nil, r.duration_us,
              bounded: r.bounded), r.timed_out?)
          end
        end
      end

      # One response-shape cluster (#1351) as a text line: its id (what `--cluster` takes), size,
      # outcome, metric ranges, hit count and the representative row's index and payload. Same
      # term-safety seam as `fuzz_row_text`: the payload is operator bytes.
      def self.fuzz_cluster_text(c : Fuzz::Clusters::Cluster, matched_only : Bool) : String
        rep = c.head(matched_only)
        String.build do |io|
          io << c.hex << "  ×" << c.count.to_s.ljust(6)
          if c.status
            io << "  " << c.status.to_s.ljust(4)
            io << "  " << range_text(human_size(c.length_min), human_size(c.length_max)).ljust(15)
            io << "  " << "#{range_text(c.words_min.to_s, c.words_max.to_s)}w".ljust(10)
          else
            # A failed send has no response to measure: its class is the whole row.
            io << "  " << "ERR #{c.error_class.try(&.label)}".ljust(33)
          end
          io << "  grpc " << rep.grpc_status if rep.grpc_status
          io << "  ws close " << rep.ws_close_code if rep.ws_close_code
          io << "  " << c.matched << " hit" if c.matched > 0
          io << "  " << c.errored << " err" if c.errored > 0 && c.status
          io << "  " << c.incomplete << " incomplete" if c.incomplete > 0
          io << "  ≈" if c.approximate?
          io << "  #" << rep.index << ' ' << term_safe(rep.payloads.join(", "))
        end
      end

      private def self.range_text(lo : String, hi : String) : String
        lo == hi ? lo : "#{lo}–#{hi}"
      end

      # The WebSocket half of a fuzz row. A separate method rather than two more branches inline:
      # `fuzz_row_text` sits exactly at the complexity limit, and these are the only clauses in
      # it that describe a different protocol.
      #
      # For a WebSocket row the `101` to its left is a constant — exactly as a gRPC target's
      # `200` is — so THIS is what the session actually did. `frames` is the INBOUND count,
      # because `length` is those frames' bytes concatenated and cannot tell one 90-byte answer
      # from thirty 3-byte keepalives. Nothing is written for an HTTP row.
      # The row's extracted values. The old `--extract` value (`extracted`, extractor 0 when
      # given) prints as it always has, `⟦value⟧` and only on a hit; each named extractor
      # (#1592) prints `LABEL=⟦value⟧` on every row, a miss as `⟦⟧`, so rows compare column by
      # column. A row read back without its run's labels falls back to `extracted` alone.
      private def self.fuzz_row_extracts(io : IO, r : Fuzz::Result) : Nil
        pairs = r.extract_pairs
        if pairs.empty?
          (extracted = r.extracted) && (io << "  ⟦" << term_safe(extracted) << '⟧')
          return
        end
        pairs.each_with_index do |(e, v), i|
          if i == 0 && e.label == Fuzz::Extractor::LEGACY_LABEL && e.loc.kind.regex?
            v && (io << "  ⟦" << term_safe(v) << '⟧')
          else
            io << "  " << term_safe(e.label) << "=⟦" << term_safe(v || "") << '⟧'
          end
        end
      end

      private def self.fuzz_row_ws(io : IO, r : Fuzz::Result) : Nil
        return unless fi = r.ws_frames_in
        io << "  ws " << fi << (fi == 1 ? " frame" : " frames")
        (cc = r.ws_close_code) && (io << " · close " << cc)
      end

      # --- authorize (access control) -----------------------------------------

      # The aggregate verdict for ONE replayed request, across its non-baseline identities.
      #
      # Same rule as the TUI master row (`AuthorizeView::Entry#verdict`): `:bypass` when ANY
      # identity was served the baseline's answer — the finding this tool exists to surface —
      # `:enforced` when every one clearly differed, `:review` otherwise, and `:error` when
      # every identity's send failed so nothing was compared (`Target#uncompared?`, the one
      # place that rule is written — calling a set of failed sends "enforced" is a clean bill
      # of health for a target that answered nothing). WHY they failed is the run summary's
      # job; per request the answer is the same either way.
      def self.authorize_verdict(t : Authorize::Target) : Symbol
        non = t.compared
        return :error if non.empty? || t.uncompared?
        return :bypass if non.any?(&.verdict.same?)
        return :enforced if non.all?(&.verdict.different?)
        :review
      end

      def self.authorize_target_json(t : Authorize::Target) : String
        JSON.build { |j| authorize_target_fields(j, t) }
      end

      def self.authorize_array_json(targets : Array(Authorize::Target)) : String
        JSON.build { |j| j.array { targets.each { |t| authorize_target_fields(j, t) } } }
      end

      def self.authorize_target_fields(j : JSON::Builder, t : Authorize::Target) : Nil
        j.object do
          j.field "flow_id", t.flow_id
          # The method and URL are CAPTURED bytes (see json_captured) — a client chose them.
          json_captured(j, "method", t.method)
          json_captured(j, "url", t.url)
          j.field "verdict", authorize_verdict(t).to_s
          j.field "same_count", t.same_count
          # Only when it bit: identities that change nothing in this request, so nothing was sent
          # for them and `verdict` does not speak for them.
          j.field "not_tested_count", t.untested_count if t.untested_count > 0
          # An object id test: each trial below then names the id it asked for.
          t.object_position.try { |where| json_captured(j, "object_position", where) }
          # Only when it bit, exactly like `blocked` below: this row's verdicts were demoted
          # to `review` because the baseline was itself refused, and a consumer scripting on
          # `verdict` needs the reason it is not `bypass` (see `Target#baseline_denied?`).
          j.field "baseline_denied", true if t.baseline_denied?
          # Only when it bit. A `"blocked":0` on every row of every ordinary run would bury the
          # one run whose traffic never left the machine.
          if t.blocked > 0
            j.field "blocked", t.blocked
            json_captured(j, "blocked_reason", t.blocked_reason)
          end
          j.field "trials" do
            j.array { t.trials.each { |tr| authorize_trial_fields(j, tr) } }
          end
        end
      end

      private def self.authorize_trial_fields(j : JSON::Builder, tr : Authorize::Trial) : Nil
        j.object do
          # The identity NAME is operator-authored config, so it stays raw — the same split
          # json_captured documents. Everything below it came off a socket.
          j.field "identity", tr.identity
          tr.object.try { |id| json_captured(j, "object_id", id) }
          j.field "control", true if tr.control?
          j.field "baseline", tr.baseline?
          j.field "verdict", tr.verdict.label
          j.field "note", tr.note if tr.note
          j.field "status", tr.meta.status
          j.field "size", tr.meta.size
          j.field "duration_us", tr.meta.duration_us
          # The DECODED body size the verdict actually compared, beside the wire size above:
          # a gzipped response makes those two numbers disagree by an order of magnitude, and
          # `same`/`different` is a claim about the decoded one.
          j.field "decoded_size", tr.summary.size
          j.field "delta", tr.delta
          json_captured(j, "error", tr.summary.error)
        end
      end

      # A one-word aggregate a reader can scan a column of. BYPASS is the only one shouted,
      # because it is the only one that means "look at this".
      def self.authorize_verdict_label(v : Symbol) : String
        case v
        when :bypass   then "[!] BYPASS  "
        when :enforced then "[ ] enforced"
        when :error    then "[x] error   "
        else                "[?] review  "
        end
      end

      # One request's block: a headline the eye can scan down the left edge for `[!] BYPASS`,
      # then one indented row per identity (identity · verdict · status · size · Δ vs baseline).
      #
      #   [!] BYPASS   #7  GET  acme.test/admin/users   1 of 2 identities matched the baseline
      #       as-captured      baseline   200   1.2 KB  —
      #       anonymous        same       200   1.2 KB  Δ status 200 · size same · time -3 ms
      def self.authorize_target_text(t : Authorize::Target) : String
        v = authorize_verdict(t)
        String.build do |io|
          io << authorize_verdict_label(v)
          io << "  #" << (t.flow_id.try(&.to_s) || "-").ljust(6)
          io << pad_cell(term_safe(t.method), 7)
          io << term_safe(t.url)
          t.object_position.try { |where| io << "  · object ids in " << term_safe(where) }
          # The count is the whole reason the headline is worth reading twice: which identities,
          # and how many of them, were served what the baseline was served.
          if v == :bypass
            total = t.compared.size # a `no_effect` identity was never sent, so it matched nothing
            io << "  · " << t.same_count << " of " << total
            if t.object_position
              io << (total == 1 ? " request" : " requests") << " for another identity's object got it"
            else
              io << " identit" << (total == 1 ? "y" : "ies") << " matched the baseline"
            end
          end
          io << "  · " << t.untested_count << " not tested" if t.untested_count > 0
          id_width = t.trials.compact_map(&.object).max_of? { |id| cell_width(term_safe(id)) } || 0
          t.trials.each { |tr| io << "\n" << authorize_trial_text(tr, id_width) }
          # Why every row on this request reads `review`: the baseline was itself refused, so
          # nothing here could be judged against it (`Authorize::Target#baseline_denied?`).
          # Said out loud because the demotion is otherwise invisible — the operator sees a
          # quiet run and cannot tell it from a clean one, and the usual cause is a fixable
          # one line away (a baseline slot whose session cookie has expired).
          if (why = t.baseline_denied_reason)
            io << "\n      ⚠ the baseline itself " << why
            io << " — an identity matching it is not evidence of a bypass"
          end
          # Sends the scope gate refused before the socket. Named here rather than left to the
          # per-trial `error` text, because a request that never left the machine must not be
          # read as evidence about the target (see `Authorize::Target#blocked`).
          if t.blocked > 0
            io << "\n      ⚠ " << t.blocked << " send" << (t.blocked == 1 ? "" : "s")
            io << " refused before the socket"
            (reason = t.blocked_reason) && (io << " — " << term_safe(reason))
          end
        end
      end

      private def self.authorize_trial_text(tr : Authorize::Trial, id_width : Int32 = 0) : String
        String.build do |io|
          io << "      "
          io << pad(term_safe(tr.identity), 20)
          tr.object.try { |id| io << pad(term_safe(id), id_width) << "  " }
          io << tr.verdict.label.ljust(10)
          io << tr.meta.status_text.ljust(5)
          io << (tr.meta.size.try { |s| human_size(s) } || "—").ljust(9)
          # The send FAILURE first, then the delta, then "—". Order matters and used to be the
          # other way round: `ExchangeMeta.delta` builds its string out of whichever of the
          # three facts both sides have, and two errored sends still have a duration each — so
          # a trial that never reached the host printed `Δ time -1.0 ms` and swallowed the one
          # thing worth reading, `connect failed: … host unreachable`. Reversed, an errored
          # non-baseline row says WHY it errored (which can differ per identity — a proxy that
          # rejects one token and times out on another), and the delta is left to the rows that
          # have numbers to subtract. The baseline still has nothing to be a delta from, and a
          # successful send has no error, so neither of those cases moved.
          io << (tr.summary.error.try { |e| term_safe(e) } || tr.delta || "—")
          # What made this verdict weaker than the numbers beside it look. The baseline's own has
          # a line to itself under the rows (`authorize_target_text`).
          tr.note.try { |why| io << "  — " << term_safe(why) } unless tr.baseline?
        end
      end

      # --- notes --------------------------------------------------------------

      # Title shown in listings: the note's title (`Notes.title` — first line with text,
      # Markdown heading marker dropped), or a positional
      # fallback for a blank note (mirrors the TUI sub-tab's "note N").
      def self.note_label(idx : Int32, text : String) : String
        note_display_label(idx, Notes.title(text).try { |line| Issues::Export.scrub_controls(line) })
      end

      private def self.note_display_label(idx : Int32, title : String?) : String
        title && !title.blank? ? title : "note #{idx + 1}"
      end

      # A title is a slice of the original note. If the entire body
      # was safe to display, every title cut from it is safe too.
      def self.note_text_parts(idx : Int32, text : String) : {String, String}
        title = Notes.title(text)
        body = Issues::Export.scrub_controls(text)
        if title && !body.same?(text)
          title = title == text ? body : Issues::Export.scrub_controls(title)
        end
        {note_display_label(idx, title), body}
      end

      # Bound each summary even when the whole document is one long line.
      NOTE_TITLE_LIMIT = 120

      # Guard a pasted title by its displayed length, after controls
      # have been removed. A blank or short prefix proves nothing.
      private def self.note_summary(idx : Int32, text : String) : String
        title = Notes.title(text)
        if title && title.bytesize > (NOTE_TITLE_LIMIT + 1) * 4
          bytes = Utf8.trim_incomplete_end(title.to_slice[0, (NOTE_TITLE_LIMIT + 1) * 4])
          prefix = Issues::Export.scrub_controls(String.new(bytes))
          if prefix.size > NOTE_TITLE_LIMIT && !prefix.blank?
            return Notes.title_preview(prefix, NOTE_TITLE_LIMIT)
          end
        end
        clean = title.try { |line| Issues::Export.scrub_controls(line) }
        Notes.title_preview(note_display_label(idx, clean), NOTE_TITLE_LIMIT)
      end

      # "* 1  title  (id 7, 12 lines, 340B)" — 1-based index, '*' marks the active note,
      # and the stable id is shown for commands such as `links --note`.
      def self.note_row_text(idx : Int32, id : Int64, text : String, current : Bool) : String
        lines = Notes.line_count(text)
        label = note_summary(idx, text)
        String.build(label.bytesize + 40) do |io|
          io << (current ? '*' : ' ') << ' '
          io << (idx + 1) << "  " << label
          io << "  (id " << id << ", " << lines << (lines == 1 ? " line, " : " lines, ")
          append_size(io, text.bytesize.to_i64)
          io << ')'
        end
      end

      # The whole note set as a JSON array. `with_text` adds each note's full body
      # (the `--all` view); without it the array is a summary (the listing view).
      def self.notes_array_json(doc : Notes::Doc, with_text : Bool, project_id : String? = nil) : String
        build_notes_json(doc, with_text, project_id) { |j| note_items(j, doc, with_text, project_id) }
      end

      # Emit --meta into the same sized buffer as the notes, including --all.
      def self.notes_metadata_json(doc : Notes::Doc, with_text : Bool, project_id : String, revision : String) : String
        build_notes_json(doc, with_text, project_id) do |j|
          j.object do
            j.field "project_id", project_id
            j.field "revision", revision
            j.field("notes") { note_items(j, doc, with_text, project_id) }
          end
        end
      end

      # Each row carries the same ID. Only reuse JSON emitted by the
      # standard encoder, even if the ID contains quotes or escapes.
      private struct NoteProjectJSON
        def initialize(id : String)
          @encoded = id.to_json
        end

        def to_json(j : JSON::Builder) : Nil
          j.raw(@encoded)
        end
      end

      private def self.note_items(j : JSON::Builder, doc : Notes::Doc, with_text : Bool, project_id : String?) : Nil
        project = project_id && project_id.bytesize > 8 && doc.size >= 16 ? NoteProjectJSON.new(project_id) : project_id
        j.array do
          doc.notes.each_with_index do |entry, i|
            note_object_fields(j, i, entry, current: doc.cur == i, with_text: with_text, project_id: project)
          end
        end
      end

      private def self.build_notes_json(doc : Notes::Doc, with_text : Bool, project_id : String?, &) : String
        # Every row repeats the project ID when present. Allow room for
        # that field in addition to the title and summary fields.
        # Only full exports need the body bytes. The 32 MiB cap limits the initial allocation.
        size = doc.notes.size.to_i64 * 128
        # Short registry IDs fit the usual estimate. Standalone database
        # IDs carry a path digest and otherwise force a second buffer.
        if project_id && project_id.bytesize > 8
          size += doc.notes.size.to_i64 * project_id.bytesize
          # A long title can still spill that buffer. Probe only the
          # preview-sized prefix, never a whole document for its title.
          doc.notes.each do |note|
            next if note.text.bytesize <= 32
            prefix = note.text.to_slice[0, Math.min(note.text.bytesize, NOTE_TITLE_LIMIT)]
            length = prefix.index(10_u8) || prefix.size
            size += length - 32 if length > 32
          end
        end
        size += doc.notes.sum(0_i64, &.text.bytesize.to_i64) if with_text
        sized_notes_json(size) { |j| yield j }
      end

      private def self.sized_notes_json(size : Int64, &) : String
        capacity = (size + size // 16 + 64).clamp(64, 32 * 1024 * 1024).to_i
        String.build(capacity) do |io|
          JSON.build(io) { |j| yield j }
        end
      end

      # One note as a standalone JSON object (the `show <n>` view).
      def self.note_object_json(idx : Int32, entry : Notes::NoteEntry, current : Bool, with_text : Bool, project_id : String? = nil) : String
        # A standalone response repeats the entire title when text is
        # requested. A long single-line body occupies the buffer twice.
        size = 128_i64 + (with_text ? entry.text.bytesize : 0)
        if with_text && entry.text.bytesize > 128
          text = entry.text
          length = text.byte_index('\n') || text.bytesize
          length = text.to_slice[0, length].index(13_u8) || length
          size += length if length > 128
        end
        sized_notes_json(size) { |j| note_object_fields(j, idx, entry, current: current, with_text: with_text, project_id: project_id) }
      end

      {% if flag?(:with_simdutf) %}
        @[Link("simdutf")]
        private lib LibSimdUTF
          fun valid_utf8 = simdutf_validate_utf8(buf : UInt8*, len : LibC::SizeT) : Bool
        end
      {% end %}

      # Most bodies are already UTF-8. Validate the whole byte range, including
      # anything after a NUL, and leave replacement of malformed sequences to Crystal.
      private def self.note_json_text(text : String) : String
        {% if flag?(:with_simdutf) %}
          return text if LibSimdUTF.valid_utf8(text, text.bytesize)
        {% else %}
          return text if Utf8.valid?(text.to_slice)
        {% end %}
        Utf8.scrub(text.to_slice)
      end

      # Text labels are terminal-scrubbed. JSON is
      # not a terminal, so ESC/CR stay (JSON escapes them and a note is multi-line BY DESIGN) —
      # but the UTF-8 half of that guarantee still applies here, and this path had neither.
      # A note body does not always originate inside gori: `gori run notes create` takes it from
      # STDIN (its own banner suggests `some-tool | gori run notes create`) or from whatever the
      # external $EDITOR wrote, so piping a gzip/binary response body stores raw non-UTF-8 bytes
      # that the settings KV round-trips verbatim — and `--format json` then emitted a document
      # whose `valid_encoding?` was false. Same split `Issues::Export.json` makes: `scrub`
      # for the multi-line body, `one_line` for the single-line title. `title` stays NILABLE —
      # its null for a blank note is the documented contract, distinct from the listing's
      # positional "note 3" fallback.
      def self.note_object_fields(j : JSON::Builder, idx : Int32, entry : Notes::NoteEntry, current : Bool, with_text : Bool, project_id : (String | NoteProjectJSON)? = nil) : Nil
        text = entry.text
        j.object do
          j.field "id", entry.id
          j.field "project_id", project_id if project_id
          j.field "index", idx + 1
          title = Notes.title(text).try { |t| Issues::Export.one_line(t) }
          preview = with_text ? title : title.try { |t| Notes.title_preview(t, NOTE_TITLE_LIMIT) }
          j.field "title", preview
          j.field "title_truncated", true if title != preview
          j.field "lines", Notes.line_count(text)
          j.field "bytes", text.bytesize
          j.field "current", current
          j.field "text", note_json_text(text) if with_text
        end
      end

      # --- sitemap tree -------------------------------------------------------

      # The host → path endpoint tree as an indented `tree(1)`-style listing. Each
      # host is a root (with its endpoint count); children draw ├─/└─ guides. An
      # endpoint node shows its method set, a folded numeric run its value count, and
      # a path tag is appended as "# memo". Hosts are separated by a blank line. Empty
      # input → "" (the caller prints an empty-state to STDERR instead).
      def self.sitemap_text(hosts : Array(Sitemap::Node)) : String
        String.build do |io|
          hosts.each_with_index do |host, i|
            io << '\n' if i > 0
            io << term_safe(host.label)
            io << "  (" << sitemap_path_count(host.endpoints) << ')' unless host.unrequested?
            io << "  (js only — never requested)" if host.unrequested?
            io << '\n'
            sitemap_text_children(host, "", io)
          end
        end
      end

      # Explicit work-list, not recursion (see `Sitemap.post_order`): this walk spent one
      # native stack frame per path segment, and a single pathologically deep captured or
      # imported path overflowed it — SIGSEGV, which no rescue can catch. `gori run sitemap`
      # is named in that comment as one of the two surfaces, but only the tree TRANSFORMS
      # were converted; these three output walkers were left recursive.
      #
      # Children are pushed in REVERSE so they pop left-to-right, which reproduces the
      # recursion's line order exactly. Note the output itself stays inherently quadratic in
      # depth (each level's guide prefix is 3 chars longer than its parent's) — that is a
      # property of the tree FORMAT, not of the traversal, and a big tree legitimately
      # produces a big listing. What changes here is that it can no longer kill the process.
      private def self.sitemap_text_children(node : Sitemap::Node, prefix : String, io : IO) : Nil
        stack = [] of {Sitemap::Node, String, Bool}
        push_text_children(stack, node, prefix)
        while entry = stack.pop?
          child, pfx, is_last = entry
          io << pfx << (is_last ? "└─ " : "├─ ")
          sitemap_node_label(child, io)
          io << '\n'
          # A folded numeric group renders collapsed (its values stay in the chip),
          # matching the TUI default. An ID fold instead descends into ONE representative
          # child, so route structure BELOW the id (/users/{uuid}/orders) survives — the
          # ids are noise, but what hangs off them is the report's whole point.
          nested = pfx + (is_last ? "   " : "│  ")
          if child.template?
            rep = child.children.find { |c| !c.children.empty? }
            push_text_children(stack, rep, nested) if rep
          elsif !child.grouped
            push_text_children(stack, child, nested)
          end
        end
      end

      private def self.push_text_children(stack : Array({Sitemap::Node, String, Bool}),
                                          parent : Sitemap::Node, prefix : String) : Nil
        last = parent.children.size - 1
        i = last
        while i >= 0
          stack << {parent.children[i], prefix, i == last}
          i -= 1
        end
      end

      private def self.sitemap_node_label(node : Sitemap::Node, io : IO) : Nil
        io << term_safe(node.label)
        if node.grouped
          io << "  (" << sitemap_fold_count(node) << ')'
          # The verbs the fold stands in for, so a collapsed row still reads as an endpoint.
          io << "  [" << term_safe(node.fold_methods.join(' ')) << ']' unless node.fold_methods.empty?
          sitemap_fold_routes(node, io)
        elsif !node.methods.empty?
          io << "  [" << term_safe(node.methods.join(' ')) << ']'
        end
        # Say it rather than silently showing a short path: this node's `path` is a PREFIX
        # of a target that ran past Sitemap::MAX_DEPTH segments.
        io << "  … +depth (truncated)" if node.truncated
        io << "  (route: no request fetched it)" if node.route
        sitemap_js_label(node, io)
        if by = node.touched_by
          io << "  (touched: " << by.join(", ") { |src, n| "#{src} #{n}" } << ')'
        end
        if t = node.tag
          io << "  # " << term_safe(t)
        end
      end

      # A fold's values that are pages no request fetched: the collapsed row is all this output
      # shows of them.
      private def self.sitemap_fold_routes(node : Sitemap::Node, io : IO) : Nil
        case count = node.children.count(&.route)
        when 0 # captured, or named by JavaScript
        when 1 then io << "  (1 route: no request fetched it)"
        else        io << "  (" << count << " routes: no request fetched them)"
        end
      end

      # A path captured JavaScript references (#1243): how many flows named it, and whether any
      # request ever did. A node carrying methods was requested, so it only gets the count.
      private def self.sitemap_js_label(node : Sitemap::Node, io : IO) : Nil
        return if node.js_refs == 0
        io << "  (js: " << (node.js_refs == 1 ? "1 flow" : "#{node.js_refs} flows")
        io << ", never requested" if node.methods.empty?
        io << ')'
      end

      private def self.sitemap_path_count(n : Int32) : String
        n == 1 ? "1 path" : "#{n} paths"
      end

      # A fold's collapsed-row count. A QUERY fold says "queries", not "values": what it
      # stands for is one endpoint requested with N different query strings, and the count
      # is of those query strings — the query-less sibling it may also have absorbed is the
      # path itself, not a variant of it.
      private def self.sitemap_fold_count(node : Sitemap::Node) : String
        return "#{node.children.size} values" unless node.query_fold
        n = Sitemap.query_variants(node)
        n == 1 ? "1 query" : "#{n} queries"
      end

      # Flat endpoint listing — one line per (origin, path) with its comma-joined method
      # set, e.g. "GET,POST  https://acme.test/api/users": a URL, so the line feeds the next
      # tool as it is (#1371 — keyed on the bare host it printed `127.0.0.1/only-tls`, which
      # named no scheme or port). A host-level tree (no origins) prefixes the bare host.
      # Pipe/grep-friendly; ID folding is
      # irrelevant here (every endpoint is listed, even folded ones, because /users/<a> and
      # /users/<b> are distinct endpoints). A QUERY fold is the one exception: it emits ONE
      # line for the path it stands for and its variants are not descended into, because
      # they are the same endpoint — which is the whole point of the fold, and this listing
      # is what a tester pipes into the next tool. `--no-fold-query` lists them all.
      # Empty → "".
      def self.sitemap_paths(hosts : Array(Sitemap::Node)) : String
        String.build do |io|
          hosts.each { |host| sitemap_host_paths(host, host.label, io) }
        end
      end

      # Iterative for the same reason as `sitemap_text_children`. Children are pushed in
      # REVERSE so they pop left-to-right, preserving the recursion's line order.
      #
      # Lines are accumulated by PATH rather than emitted per node, because a query fold is
      # the one node whose path can repeat: `/api/users` and `/api/users?page=1` fold onto a
      # path that is also a real directory node, and this listing promises one line per
      # (host, path). The two nodes' verbs merge into that line, first-seen order kept.
      private def self.sitemap_host_paths(root : Sitemap::Node, host : String, io : IO) : Nil
        order = [] of String
        verbs = {} of String => Array(String)
        stack = [root]
        while node = stack.pop?
          if node.query_fold
            # The fold's own path + the union of its variants' verbs, then STOP: descending
            # would print the query strings this format is asked to collapse.
            collect_path_line(order, verbs, node.path, node.fold_methods)
            next
          end
          collect_path_line(order, verbs, node.path, node.methods)
          i = node.children.size - 1
          while i >= 0
            stack << node.children[i]
            i -= 1
          end
        end
        order.each do |path|
          io << term_safe(verbs[path].join(',')) << "  " << term_safe(host) << term_safe(path) << '\n'
        end
      end

      # One (host, path) line's method set, merged when a path is reached twice (see above).
      private def self.collect_path_line(order : Array(String), verbs : Hash(String, Array(String)),
                                         path : String, methods : Array(String)) : Nil
        return if methods.empty?
        if have = verbs[path]?
          methods.each { |m| have << m unless have.includes?(m) }
        else
          verbs[path] = methods.dup
          order << path
        end
      end

      # The endpoint tree as JSON: an array of host objects, each `{host, scheme, port, origin,
      # endpoints, tag?, children}` — one per ORIGIN, `host` the bare host. A child node is `{label, path, methods?, tag?, children?}`,
      # or for a synthetic fold `{label, grouped:true, template?, methods?, children}` — an
      # id fold has no path, `template` ("{uuid}"/"{hex}"/"{date}") marks an ID fold as
      # opposed to a numeric run, and its `methods` are the UNION of its children's verbs. A
      # QUERY fold is marked `query_fold:true` and DOES carry `path` (the path-only endpoint)
      # plus `queries` (how many query strings it stands for). Under `--js-refs` a node may add
      # `js_refs` (flows whose JavaScript references it) and `unrequested:true` (it exists only
      # because of such a reference; a host can carry it too). Under `--routes` a page a client
      # was on and no request fetched carries `route`: its `url`, `flow_id` (the newest request
      # sent from it) and `document` (the path of the document whose hooked script reported it),
      # each of the last two only when known. It is `unrequested` unless traffic reaches something
      # below it. An endpoint or query fold an
      # active tool sent flows to adds `touched_by` (tool → recorded flows or saved fuzz results). The stable, documented machine contract. Unlike the text tree
      # (which collapses a numeric fold and shows one representative under an ID fold),
      # JSON always keeps every child nested — the complete tree, with `grouped` as the
      # hint so a consumer can collapse it itself.
      #
      # Emitted by hand to an IO rather than through JSON::Builder: the tree nests one
      # object + one "children" array per path segment (~2 JSON levels each), and
      # JSON::Builder capped nesting at 100 (1024 now, see json_nesting.cr — still a cap a
      # path can reach), so a captured path ~45 segments deep tore
      # the whole report down with `JSON::Error: Nesting of 100 is too deep`. A security
      # tool must not silently truncate the endpoint tree, so we drop the artificial
      # ceiling instead — String#to_json still does every value's escaping, so the bytes
      # are identical to what the builder produced for shallow trees.
      def self.sitemap_json(hosts : Array(Sitemap::Node)) : String
        String.build do |io|
          io << '['
          hosts.each_with_index do |h, i|
            io << ',' if i > 0
            sitemap_host_json(io, h)
          end
          io << ']'
        end
      end

      private def self.sitemap_host_json(io : IO, host : Sitemap::Node) : Nil
        io << '{'
        # host.label/tag are captured/user data and can be invalid UTF-8 (see
        # Sitemap.template_class) — `scrub` keeps this valid UTF-8 JSON. Not `term_safe`:
        # `to_json` escapes control bytes, and its badges would rewrite the value a script
        # reads (see `json_captured`).
        # `host` stays the BARE host — the documented key, and what `sitemap tag --host` takes
        # — and a root built from origins adds where its endpoints were sent (#1371): two
        # ports of one host are two objects, told apart by `scheme`/`port`. `origin` is the
        # prefix `--format paths` prints, so a consumer need not rebuild the default-port and
        # IPv6-bracket rules itself.
        io << %("host":)
        host.host.scrub.to_json(io)
        if o = host.origin
          io << %(,"scheme":)
          o.scheme.scrub.to_json(io)
          io << %(,"port":) << o.port
          io << %(,"origin":)
          o.label.scrub.to_json(io)
        end
        io << %(,"endpoints":)
        host.endpoints.to_json(io)
        if t = host.tag
          io << %(,"tag":)
          t.scrub.to_json(io)
        end
        io << %(,"unrequested":true) if host.unrequested?
        sitemap_children_json(io, host)
        io << '}'
      end

      private def self.sitemap_route_json(io : IO, r : PageRoutes::Route) : Nil
        io << %(,"route":{"url":)
        r.url.scrub.to_json(io)
        r.flow_id.try { |id| io << %(,"flow_id":) << id }
        if doc = r.document
          io << %(,"document":)
          doc.scrub.to_json(io)
        end
        io << '}'
      end

      # Everything a node object emits BEFORE its "children" array — split out so the walk
      # below can be iterative. The caller closes the object (and the array, if any).
      private def self.sitemap_node_json_open(io : IO, node : Sitemap::Node) : Nil
        io << '{'
        io << %("label":)
        node.label.scrub.to_json(io)
        # A fold is synthetic — its `path` is always "" and carries no meaning, so it is
        # omitted rather than emitted as an empty string. `template` names the id class
        # so a consumer can tell an id fold from a numeric run without parsing labels.
        if node.grouped
          io << %(,"grouped":true)
          if node.template? # one of TEMPLATE_LABELS: always plain ASCII
            io << %(,"template":)
            node.label.to_json(io)
          elsif node.query_fold
            # The one fold that DOES carry a path: its label is a real path segment, and
            # `queries` is how many query strings it stands for (the variants are still
            # nested as children, each with its own full path).
            io << %(,"query_fold":true,"path":)
            node.path.scrub.to_json(io)
            io << %(,"queries":)
            Sitemap.query_variants(node).to_json(io)
          end
        else
          io << %(,"path":)
          node.path.scrub.to_json(io)
        end
        # On a fold these are the union of its children's verbs, not its own.
        verbs = node.grouped ? node.fold_methods : node.methods
        unless verbs.empty?
          io << %(,"methods":[)
          verbs.each_with_index do |m, i|
            io << ',' if i > 0
            m.scrub.to_json(io)
          end
          io << ']'
        end
        if t = node.tag
          io << %(,"tag":)
          t.scrub.to_json(io)
        end
        # `path` here is a PREFIX of the captured target — see Sitemap::MAX_DEPTH. Emitted
        # so a consumer can tell a real leaf from a cut one instead of trusting the path.
        io << %(,"truncated":true) if node.truncated
        # `js_refs`: flows whose JavaScript references this path (`--js-refs`, #1243).
        # `route`: a client was on this page (`--routes`).
        # `unrequested`: the node exists only because of one of the two — no captured request
        # reaches it or anything under it, and it never carries `methods`.
        io << %(,"js_refs":) << node.js_refs if node.js_refs > 0
        node.route.try { |r| sitemap_route_json(io, r) }
        io << %(,"unrequested":true) if node.unrequested?
        # Active tool token → recorded flows or saved fuzz results (`Sitemap::Coverage`); absent when none touched it.
        if by = node.touched_by
          io << %(,"touched_by":)
          by.to_json(io)
        end
      end

      # Iterative for the same reason as `sitemap_text_children`. Unlike the text walks this
      # one has to emit AFTER a node's subtree too (the closing `]}`), so the work-list is a
      # union: a Node means "open this node", a String is literal bytes to emit. The closer
      # is pushed BEFORE the children so it pops after them, and `push_json_children` interleaves
      # the sibling commas — together that reproduces the recursion's bytes exactly.
      private def self.sitemap_children_json(io : IO, node : Sitemap::Node) : Nil
        return if node.children.empty?
        io << %(,"children":[)
        stack = [] of Sitemap::Node | String
        push_json_children(stack, node)
        while item = stack.pop?
          if item.is_a?(String)
            io << item
            next
          end
          sitemap_node_json_open(io, item)
          if item.children.empty?
            io << '}'
          else
            io << %(,"children":[)
            stack << "]}"
            push_json_children(stack, item)
          end
        end
        io << ']'
      end

      # Push `parent`'s children so they POP in order, with a comma before every one but the
      # first (pushed after the node it follows, since the stack reverses everything).
      private def self.push_json_children(stack : Array(Sitemap::Node | String), parent : Sitemap::Node) : Nil
        i = parent.children.size - 1
        while i >= 0
          stack << parent.children[i]
          stack << "," if i > 0
          i -= 1
        end
      end

      # The unit is picked from the value this method WILL PRINT — one decimal — and not from
      # the raw quotient, so a size just under a boundary rolls up instead of naming a quantity
      # outside its own scale: 1,048,570 bytes is 1023.99 KiB, and the raw test printed it as
      # `1024.0kB`. That is the RULE `Tui::Fmt.size` states for the History column, and it is
      # the rule — not the rendering — that the two surfaces share: `Fmt` writes a whole number
      # at and above 10, so its own boundary test is `.round`, and a size in the last half-cell
      # of a unit (1,048,100 bytes) is `1023.5kB` here and `1.0MB` there. Both are inside their
      # own scale, which is all this rule promises; do not pin the two spellings equal for an
      # arbitrary input.
      def self.human_size(bytes : Int64) : String
        String.build { |io| append_size(io, bytes) }
      end

      private def self.append_size(io : String::Builder, bytes : Int64) : Nil
        return io << bytes << "B" if bytes < 1024
        v = bytes / 1024.0
        rounded = rounded1(v)
        return io << rounded << "kB" if rounded < 1024
        v /= 1024.0
        rounded = rounded1(v)
        return io << rounded << "MB" if rounded < 1024
        v /= 1024.0
        rounded = rounded1(v)
        return io << rounded << "GB" if rounded < 1024
        io << rounded1(v / 1024.0) << "TB"
      end

      # Same rounding rule as `human_size`, plus the minute and hour tiers `Tui::Fmt.dur`
      # carries: a 3.5-hour long poll (a real captured shape — a hanging GET on a
      # notifications endpoint) read `12600.0s` here and `3.5h` in the History column beside
      # it. The CLI keeps its own one-decimal spelling — it has no six-column cell to defend —
      # so only which unit is chosen changes, never how the number is written.
      def self.human_us(micros : Int64) : String
        String.build { |io| append_us(io, micros) }
      end

      private def self.append_us(io : String::Builder, micros : Int64) : Nil
        return io << micros << "µs" if micros < 1000
        v = micros / 1000.0
        rounded = rounded1(v)
        return io << rounded << "ms" if rounded < 1000
        v /= 1000.0
        rounded = rounded1(v)
        return io << rounded << "s" if rounded < 60
        v /= 60.0
        rounded = rounded1(v)
        return io << rounded << "m" if rounded < 60
        io << rounded1(v / 60.0) << "h"
      end

      # Local ISO-8601 from unix micros (the store's created_at unit). Lossy on purpose: this
      # is the field a human reads off a terminal, so it stays in the operator's timezone and
      # drops the micros. `Gori.iso_micros` is the machine-readable one.
      #
      # Through `LocalTime` because `to_local` RAISES for some operators and not others: a
      # stored instant near `Time::MAX` plus a POSITIVE utc offset lands past it, so
      # `TZ=Asia/Seoul` and `TZ=Europe/Berlin` got `ArgumentError: Invalid time: seconds out
      # of range` where `TZ=UTC` and `TZ=America/New_York` printed the row. Reachable from
      # ordinary data — a HAR entry dated `9999-12-31T23:59:59.999Z` imports without
      # complaint — and because the row is then STORED, every later `history --format json`
      # died on it after writing `[` and some rows, handing a script an invalid document
      # rather than an error it could see. The same helper guards the eight render paths that
      # read `created_at` the same way; see `Gori::LocalTime`.
      def self.iso_time(micros : Int64) : String
        LocalTime.format(micros, "%Y-%m-%dT%H:%M:%S%:z")
      end

      # Choose the unit and render it using the same rounded value.
      private def self.rounded1(n : Float64) : Float64
        (n * 10).round / 10.0
      end
    end
  end
end
