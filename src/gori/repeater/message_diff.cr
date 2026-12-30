require "../raw_json"
require "./diff"
require "./message_lines"

module Gori
  module Repeater
    # Two messages → the rows of their line diff, for every surface that compares messages.
    #
    # An API answers in minified JSON, one line however large, and a line diff of two such
    # bodies is the whole body removed and the whole body added. So when both bodies are JSON
    # objects/arrays and at least one sits on a single line, both are re-indented first.
    #
    # The re-indent is `RawJson.reindent`, which changes only the whitespace BETWEEN tokens:
    # duplicate keys, key order, `1` vs `1.0` and escape spelling are what a tester compares,
    # and a parse + pretty-print would erase each of them. `Comparison#layout` says what was
    # done, and a surface must pass it on: the rows are then not the captured lines (P7).
    module MessageDiff
      # Past this many re-indented bytes (or `RawJson`'s nesting limit) a body is left as it
      # is. It bounds what a hostile body — short values under deep nesting — can expand to.
      MAX_JSON_BYTES = 4 * 1024 * 1024

      enum Layout
        # The lines as `MessageLines` gives them: not JSON, already on several lines, the same
        # bytes on both sides, or the caller asked for it. Nothing to report.
        Raw
        Reindented
        # Same tokens, different bytes: re-indenting would erase the only difference there is,
        # so the bodies are compared as they are.
        WhitespaceOnly
        # Re-indented, the changed part passes `Diff::MAX_LINES`, where the raw lines fit. A
        # complete diff of two long lines beats a readable one that lost its tail.
        TooLong
      end

      # One message to compare. `body` is the body to SHOW, so a response's is already decoded;
      # `tail_note` names what the decoding left out of it (`MessageLines.tail_note`).
      record Side, head : Bytes?, body : Bytes?, error : String? = nil, tail_note : String? = nil do
        def self.decoded(head : Bytes?, body : Bytes?, error : String? = nil) : self
          new(head, MessageLines.display_body(head, body), error, MessageLines.tail_note(head, body))
        end

        # The display lines under `layout`: what `compare` diffed, for a caller that pairs rows
        # with a second copy of the message. As many as `Diff` can read: only a re-indented
        # document is walked past the cap (`Diff.lines_past_cap`).
        def lines(layout : Layout = Layout::Raw) : Array(String)
          return lines_with(MessageDiff.reindent(body)) if layout.reindented?
          MessageLines.of(head, body, decode: false, error: error, limit: Diff::LINES_READ, tail_note: tail_note)
        end

        # :nodoc:
        def lines_with(json : String?, reuse : Array(String)? = nil) : Array(String)
          MessageLines.of(head, body, decode: false, error: error, body_text: json, tail_note: tail_note, reuse: reuse)
        end
      end

      # A captured message to diff against later, decoded when a diff first asks. The Repeater
      # keeps one per tab from project open on, and most are never compared.
      class Baseline
        def initialize(@head : Bytes?, @body : Bytes?)
        end

        getter side : Side do
          decoded = Side.decoded(@head, @body)
          @body = nil # the decoded copy replaces it
          decoded
        end
      end

      # `a` and `b` are the lines `rows` were read from, not always the whole of a message: past
      # the cap a side stops at `Diff::LINES_READ`.
      record Comparison,
        a : Array(String),
        b : Array(String),
        rows : Array(DiffLine),
        truncated : Bool,
        layout : Layout do
        def truncated? : Bool
          truncated
        end

        def change_count : Int32
          Diff.change_count(rows)
        end

        # This diff of two REDACTED copies, printed for `captured`. Redaction rebuilds a JSON
        # body, so a pair that differed only in whitespace no longer does, and the reason its
        # rows show no change has to come from the captured pair.
        def standing_for(captured : Comparison) : Comparison
          layout.raw? && captured.layout.whitespace_only? ? copy_with(layout: captured.layout) : self
        end

        # What was done to the bodies, in one line; nil when nothing was. `opt_out` is the
        # surface's own spelling of the switch back to the raw lines.
        def note(opt_out : String) : String?
          case layout
          in .raw?             then nil
          in .reindented?      then "JSON bodies re-indented; whitespace between tokens is not compared; #{opt_out} compares the lines as they are"
          in .whitespace_only? then "the JSON bodies differ only in whitespace, so their lines are compared as they are"
          in .too_long?        then "JSON bodies compared as they are: re-indented, the changed part is over #{Diff::MAX_LINES} lines/side"
          end
        end

        # `note` for a row or a footer the TUI draws, where there is no switch to name.
        def short_note : String?
          case layout
          in .raw?             then nil
          in .reindented?      then "JSON re-indented"
          in .whitespace_only? then "JSON differs only in whitespace"
          in .too_long?        then "JSON too long to re-indent"
          end
        end

        # The same fact as JSON fields, absent when there is nothing to say.
        def emit_layout(j : JSON::Builder, opt_out : String) : Nil
          return unless text = note(opt_out)
          j.field "json_layout", layout.to_s.underscore
          j.field "json_layout_note", text
        end
      end

      # `raw` keeps the lines as they are. `expand` re-indents two bodies with the same tokens
      # too: for the REDACTED copies of a pair whose captured bodies were re-indented, where
      # equal means the change is behind the redaction, not that there is nothing to lay out.
      def self.compare(a : Side, b : Side, *, raw : Bool = false, expand : Bool = false) : Comparison
        return raw_comparison(a, b) if raw
        pair = reindent_pair(a.body, b.body, expand)
        return raw_comparison(a, b) unless pair
        json_a, json_b = pair
        if !expand && json_a.strip == json_b.strip
          return raw_comparison(a, b, Layout::WhitespaceOnly)
        end
        lines_a = a.lines_with(json_a)
        # A one-field edit can leave thousands of identical display
        # lines. Reuse only exact byte matches at the same position.
        lines_b = b.lines_with(json_b, reuse: lines_a)
        rows, cut = Diff.lines_past_cap(lines_a, lines_b) do
          fallback = raw_comparison(a, b, Layout::TooLong)
          return fallback unless fallback.truncated?
        end
        Comparison.new(lines_a, lines_b, rows, cut, Layout::Reindented)
      end

      private def self.raw_comparison(a : Side, b : Side, layout : Layout = Layout::Raw) : Comparison
        lines_a = a.lines
        # Identical display inputs include the head, error and tail
        # note. Preserve two independent arrays of immutable strings.
        # Never scan the unread tail of a capped document for equality.
        lines_b = lines_a.size < Diff::LINES_READ && a == b ? lines_a.dup : b.lines
        Comparison.new(lines_a, lines_b, Diff.lines(lines_a, lines_b), Diff.truncated?(lines_a, lines_b), layout)
      end

      private def self.reindent_pair(a : Bytes?, b : Bytes?, expand : Bool) : {String, String}?
        return nil unless a && b
        doc_a = document(a)
        doc_b = document(b)
        return nil unless doc_a && doc_b
        # Two bodies the origin already laid out keep its lines.
        return nil if doc_a.includes?(0x0A_u8) && doc_b.includes?(0x0A_u8)
        # Identical bytes keep the raw layout unless the caller needs a
        # row-for-row projection of a previously expanded comparison.
        return nil if !expand && a == b
        json_a = reindent(a) || return nil
        json_b = reindent(b) || return nil
        {json_a, json_b}
      end

      # nil when the body is not exactly one JSON value, or is past the limits. A BOM, a
      # `)]}',` prefix and NDJSON all fall out here, and so does a body with a NUL.
      def self.reindent(body : Bytes?) : String?
        body.try { |bytes| RawJson.reindent(bytes, "  ", MAX_JSON_BYTES) }
      end

      # The body without its outer whitespace, when it opens as an object or an array. A final
      # newline does not make a minified body a laid-out one.
      private def self.document(body : Bytes) : Bytes?
        first = body.index { |byte| !json_space?(byte) } || return nil
        return nil unless body[first] == '{'.ord || body[first] == '['.ord
        last = body.rindex { |byte| !json_space?(byte) } || first
        body[first..last]
      end

      private def self.json_space?(byte : UInt8) : Bool
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
      end
    end
  end
end
