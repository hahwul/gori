require "json"
require "../../utf8"
require "../../store"
require "../../repeater/message_diff"
require "../../repeater/exchange_meta"
require "../serialize"

module Gori
  module MCP
    class Tools
      # Diff two flows' request or response — the MCP counterpart of the TUI's
      # Comparer tab (src/gori/tui/comparer_view.cr). `Repeater::MessageDiff` builds the lines
      # and the rows, as for `gori run compare`. The Comparer tab goes through the same
      # module, JSON re-indent included; `raw_lines` has no counterpart there.
      @[Tool("compare_flows", feature: "comparer")]
      private def compare_flows(h) : Result
        id_a = required_id(h, "flow_id_a")
        id_b = required_id(h, "flow_id_b")
        detail_a = store.get_flow(id_a)
        return not_found("no flow with id #{id_a}") unless detail_a
        detail_b = store.get_flow(id_b)
        return not_found("no flow with id #{id_b}") unless detail_b

        pane_raw = str(h, "pane")
        pane_s = pane_raw.try(&.strip.downcase)
        if pane_s && !MESSAGE_SIDES.includes?(pane_s)
          return err("invalid 'pane' #{pane_raw.inspect} (expected #{MESSAGE_SIDES.join("|")})", "INVALID_ARGUMENT", field: "pane")
        end
        pane = pane_s == "request" ? :request : :response
        changes_only = bool_arg(h, "changes_only", false)
        include_sensitive = bool_arg(h, "include_sensitive", false)
        context = optional_int_arg(h, "context")
        if context && context < 0
          return err("invalid 'context' #{context} (expected >= 0)", "INVALID_ARGUMENT", field: "context")
        end
        if context && changes_only
          return err("'changes_only' and 'context' are mutually exclusive", "INVALID_ARGUMENT", field: "context")
        end

        raw_lines = bool_arg(h, "raw_lines", false)
        captured = Repeater::MessageDiff.compare(compare_side(detail_a, pane), compare_side(detail_b, pane), raw: raw_lines)
        # The same argument `identical` already makes about a diff cut at MAX_LINES, applied to
        # the cut that happened BEFORE this tool saw the bytes: the proxy stops storing a body
        # at the capture ceiling, so two flows cut at 2 KiB with matching prefixes diff to zero
        # changes. Reporting `identical:true` there is a claim about megabytes gori never held.
        # Named per side, because "which one was cut" is what decides whether the comparison is
        # salvageable by re-sending one of them.
        cut_sides = [] of String
        cut_sides << "a" if detail_a.body_truncated?(pane)
        cut_sides << "b" if detail_b.body_truncated?(pane)
        truncated = captured.truncated? || !cut_sides.empty?
        change_count = captured.change_count
        shown, redaction, shown_redacted = redact_diff(captured, detail_a, detail_b, pane, include_sensitive, raw_lines)
        full_diff = shown.rows
        # `context` folds the unchanged runs to counted markers; `changes_only` drops them
        # outright. Folding is the one an agent wants for a long response: it keeps the
        # changes readable in place without claiming the message had nothing else in it.
        # Keep Int64 until each_visible clamps the context to the row count.
        diff = Repeater::Diff::Projection.new(full_diff, context, changes_only)
        # Bound the emitted diff by BYTES, not just MAX_LINES (a line count). A decoded
        # response body can be one enormous line (minified JS/JSON, a base64 data URI up
        # to the 32 MiB decode ceiling), so a 1500-line diff could still be tens of MiB in
        # a single JSON-RPC response. Cap each line's text and the total; flag `truncated`.
        capped, byte_truncated, text_bytes = cap_diff_bytes(diff)
        # Re-indented, a long body is thousands of unchanged rows, and the budget can run out
        # before the first change. Fold them then, rather than reply with only what did not change.
        if byte_truncated && shown.layout.reindented? && !context && !changes_only
          folded = Repeater::Diff::Projection.new(full_diff, Repeater::Diff::FOLD_CONTEXT.to_i64)
          capped, byte_truncated, text_bytes = cap_diff_bytes(folded)
        end
        truncated ||= byte_truncated

        Result.new(compare_json(capped.size, text_bytes) do |j, io|
          j.object do
            j.field "flow_id_a", id_a
            j.field "flow_id_b", id_b
            j.field "pane", pane.to_s
            j.field "origin", pane == :request ? "client" : "target" # whose bytes `diff[].text` holds (#1586)
            j.field "changed_lines", change_count
            # `identical` is a stronger claim than `changed_lines: 0` and has to earn it:
            # over a CUT diff the honest answer is "unknown", not "the same". `truncated`
            # sits beside it either way, but an agent reading one field should not be told
            # two responses match when only their first MAX_LINES lines were compared.
            j.field "identical", change_count == 0 && !truncated
            j.field "truncated", truncated
            shown.emit_layout(j, "raw_lines:true")
            Serialize.emit_redaction_note(j, redaction)
            if shown_redacted
              j.field "diff_of_redacted_copies", true
              j.field "diff_of_redacted_copies_note",
                "the redaction profile rewrote a body, so `diff` compares the two redacted copies and a change " \
                "inside a redacted value may not show as a row; `changed_lines` and `identical` are over the " \
                "captured bytes. Pass include_sensitive:true for the diff of the captured messages"
            end
            unless cut_sides.empty?
              j.field "source_truncated" { j.array { cut_sides.each { |side| j.string side } } }
              j.field "source_truncated_note",
                "the capture cap cut the #{pane} body on #{cut_sides.size == 2 ? "both flows" : "flow #{cut_sides.first}"} " \
                "before this diff saw it, so only the stored prefix was compared and `identical` cannot be true here — " \
                "re-send with send_request to compare whole bodies"
            end
            j.field "meta" do
              j.object do
                meta_a = Repeater::ExchangeMeta.of(detail_a.row)
                meta_b = Repeater::ExchangeMeta.of(detail_b.row)
                {"a" => meta_a, "b" => meta_b}.each do |name, m|
                  j.field name, {status: m.status, size: m.size, duration_us: m.duration_us}
                end
                j.field "delta", Repeater::ExchangeMeta.delta(meta_a, meta_b)
              end
            end
            j.field("diff") { j.array { write_compare_rows(io, capped) } }
          end
        end)
      end

      # The cap has already counted the text bytes. Allow space for the
      # metadata and each fixed row envelope as well. This is a capacity
      # hint only. Quoted text and extra notes can still grow the buffer.
      private def compare_json(rows : Int32, text_bytes : Int32, & : JSON::Builder, String::Builder ->) : String
        String.build(512 + rows * 27 + text_bytes) do |io|
          JSON.build(io) { |json| yield json, io }
        end
      end

      # The outer builder owns the array delimiters. These are the only
      # four row shapes. Write their fixed keys once per row and leave
      # every line, including any quotes and controls, to the JSON encoder.
      private def write_compare_rows(io : String::Builder, rows : Array({String, String, Int32})) : Nil
        return if rows.empty?
        encoder = JSON::Builder.new(io)
        rows.each_with_index do |(kind, text, hidden), i|
          io << ',' unless i == 0
          case kind
          when "fold"
            io << %({"kind":"fold","hidden":) << hidden << '}'
            next
          when "add"  then io << %({"kind":"add","text":)
          when "del"  then io << %({"kind":"del","text":)
          when "same" then io << %({"kind":"same","text":)
          else             raise "unexpected diff kind: #{kind}"
          end
          encoder.document { encoder.string(text) }
          io << '}'
        end
      end

      # Total byte budget for a compare_flows diff's emitted `text` (across all lines),
      # and the per-line ceiling. Generous enough for real request/response diffs while
      # keeping one call off the multi-MB JSON-RPC cliff every other read tool avoids. Above
      # REPLY_ROWS_BUDGET on purpose (#1659): the diff has no offset or file to hold the rest,
      # so a lower cap would only lose lines; `context` / `changes_only` are how it shrinks.
      COMPARE_MAX_DIFF_BYTES = 256 * 1024
      COMPARE_MAX_LINE_BYTES = Serialize::MAX_TEXT # 64 KiB — a single huge line still shows a prefix
      # A row costs its JSON envelope too, which `text` bytes do not count. A diff inside the line
      # cap never passes this; only a re-indented body with long unchanged runs can.
      COMPARE_MAX_ROWS = 2 * Repeater::Diff::MAX_LINES

      # Trim the diff to the byte budget: cap each line's text (byte-safe, then scrub so a
      # cut through a multi-byte UTF-8 sequence can't emit invalid UTF-8 onto the stdio
      # stream), stop once the total budget is spent. Returns the kept rows,
      # whether anything was trimmed, and the number of text bytes kept.
      private def cap_diff_bytes(diff : Repeater::Diff::Projection) : {Array({String, String, Int32}), Bool, Int32}
        budget = COMPARE_MAX_DIFF_BYTES
        kept = [] of {String, String, Int32}
        trimmed = false
        diff.each do |f|
          if budget <= 0 || kept.size >= COMPARE_MAX_ROWS
            trimmed = true
            break
          end
          unless dl = f.line
            # A fold marker costs no text budget — it carries a count, not bytes.
            kept << {"fold", "", f.hidden}
            next
          end
          text = dl.text
          if text.bytesize > COMPARE_MAX_LINE_BYTES
            text = clipped_text(text, COMPARE_MAX_LINE_BYTES)
            trimmed = true
          end
          if text.bytesize > budget
            text = clipped_text(text, budget)
            trimmed = true
          end
          budget -= text.bytesize
          kept << {dl.kind.label, text, 0}
        end
        {kept, trimmed, COMPARE_MAX_DIFF_BYTES - budget}
      end

      # Keep String#scrub's one replacement per incomplete byte. A
      # prefix ending inside a character has at most three such bytes.
      # With malformed input elsewhere keep the full scrub semantics.
      private def clipped_text(text : String, size : Int32) : String
        bytes = text.to_slice[0, size]
        prefix = Utf8.trim_incomplete_end(bytes)
        return String.new(bytes).scrub unless Utf8.valid?(prefix)
        return String.new(prefix) if prefix.size == size

        missing = size - prefix.size
        String.build(prefix.size + missing * 3) do |io|
          io.write(prefix)
          missing.times { io << '�' }
        end
      end

      private def compare_side(d : Store::FlowDetail, pane : Symbol) : Repeater::MessageDiff::Side
        if pane == :request
          Repeater::MessageDiff::Side.new(redacted_head(d.request_head, true), d.request_body)
        else
          Repeater::MessageDiff::Side.decoded(redacted_head(d.response_head, true), d.response_body, d.error)
        end
      end

      # The diff is taken over the CAPTURED lines and only its `text` is redacted. Redacting
      # first and diffing second decided the verdict on the redacted copy, so the same request
      # sent as Alice and as Bob — the comparison authorization testing is — came back
      # `identical:true` when both tokens read alike. Redaction decides what a line SHOWS, never
      # whether it changed: a changed credential is a del/add pair of masks, each with its own
      # tag (or none, see `Redact.mask`).
      #
      # The shown text is redacted the way `get_flow` redacts the same flows: header values, and
      # the body through the project's ambient redaction profile (#1035), which this tool skipped.
      #
      # Header redaction keeps every line where it was, so when it is all that applied the rows
      # are paired with their redacted twins by walking `Diff.lines`' output with two cursors
      # (Same advances both, Del `a`, Add `b`). A profile that rewrote a body also reframes its
      # head (`Redact::Wire` moves Content-Length, drops a coding), so its lines no longer sit
      # where the captured ones did: then the rows shown are a diff of the two redacted copies,
      # and the third element says so — `changed_lines`/`identical` still describe the bytes.
      #
      # A JSON re-indent always runs AFTER the redaction, on the copy it produced. Pairing needs
      # the twins laid out as the captured lines were, so they take `captured.layout`.
      private def redact_diff(captured : Repeater::MessageDiff::Comparison, detail_a : Store::FlowDetail,
                              detail_b : Store::FlowDetail, pane : Symbol, include_sensitive : Bool,
                              raw_lines : Bool) : {Repeater::MessageDiff::Comparison, Serialize::RedactionNote?, Bool}
        return {captured, nil, false} if include_sensitive
        diff = captured.rows
        cut = captured.truncated?
        matcher = Redact::Policy.ambient(store)
        side_a, hits_a, decoded_a = shown_side(detail_a, pane, matcher)
        side_b, hits_b, decoded_b = shown_side(detail_b, pane, matcher)
        shown_a = side_a.lines(captured.layout)
        shown_b = side_b.lines(captured.layout)
        note = matcher.try { |m| Serialize::RedactionNote.new(m.profile.name, hits_a + hits_b, 0, decoded_a || decoded_b) }
        # A CUT diff dropped its unprovable tail (`Diff.drop_cut_tail`), so it may walk fewer
        # lines than a side shows; the cursors only need never to run past one.
        if hits_a + hits_b > 0 || !walks?(shown_a.size, diff.count { |dl| !dl.kind.add? }, cut) ||
           !walks?(shown_b.size, diff.count { |dl| !dl.kind.del? }, cut)
          shown = Repeater::MessageDiff.compare(side_a, side_b, raw: raw_lines, expand: captured.layout.reindented?)
          return {shown.standing_for(captured), note, true}
        end
        i = 0
        k = 0
        rows = diff.map do |dl|
          text = case dl.kind
                 when .add?
                   shown_b[k].tap { k += 1 }
                 when .del?
                   shown_a[i].tap { i += 1 }
                 else
                   shown_a[i].tap { i += 1; k += 1 }
                 end
          Repeater::DiffLine.new(dl.kind, text)
        end
        {captured.copy_with(a: shown_a, b: shown_b, rows: rows), note, false}
      end

      private def walks?(shown : Int32, walked : Int32, cut : Bool) : Bool
        cut ? walked <= shown : walked == shown
      end

      # One side as shown: header values redacted, and the pane's body through the
      # profile when it has one — only the pane being diffed is decoded and sanitized. Returns
      # the side, the profile's hit count and whether it decoded.
      private def shown_side(d : Store::FlowDetail, pane : Symbol,
                             matcher : Redact::Matcher?) : {Repeater::MessageDiff::Side, Int32, Bool}
        head, body = pane == :request ? {d.request_head, d.request_body} : {d.response_head, d.response_body}
        hits = 0
        decoded = false
        if matcher && body && !body.empty?
          clean = Redact::Wire.message(head, body, matcher)
          if clean.count > 0
            hits = clean.count
            decoded = clean.decoded?
            head = clean.head unless head.nil?
            body = clean.body
          end
        end
        side = if pane == :request
                 Repeater::MessageDiff::Side.new(redacted_head(head, false), body)
               else
                 Repeater::MessageDiff::Side.decoded(redacted_head(head, false), body, d.error)
               end
        {side, hits, decoded}
      end

      # Authorization/Cookie/Set-Cookie/API-key header VALUES are [REDACTED] unless
      # include_sensitive:true — same default as get_flow/intercept_get/
      # get_repeater_context. `redact_diff` applies it to the diff's text only.
      private def redacted_head(head : Bytes?, include_sensitive : Bool) : Bytes?
        return head unless head
        Serialize.redact_head(String.new(head).scrub, include_sensitive).to_slice
      end

      # The tools/list schemas for the flow comparison tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_compare_tools(j : JSON::Builder) : Nil
        tool j, "compare_flows",
          "Line-diff two flows' request or response. Response bodies are decoded first; " \
          "request bodies byte-faithful. One-line JSON is re-indented (`json_layout`). Returns {changed_lines, identical, truncated, " \
          "source_truncated, meta (per-side status/size/duration + `delta`), diff:[{kind: " \
          "same|add|del, text} | {kind: fold, hidden}]} (add = only in B). `identical` is true " \
          "only over a COMPLETE comparison: a cap-cut diff or capture-cut body " \
          "(`source_truncated`) sets `truncated` and leaves it false. Credential headers are " \
          "[REDACTED:tag] in the text unless include_sensitive, but diffed on captured values." do |s|
          s.field "flow_id_a", intprop("first flow id (the 'original' side)"), required: true
          s.field "flow_id_b", intprop("second flow id (the 'new' side)"), required: true
          s.field "pane", enumprop("which half of the two flows to diff (default response)", MESSAGE_SIDES)
          s.field "changes_only", boolprop("omit unchanged lines")
          s.field "context", intprop("collapse unchanged runs to {kind:fold,hidden}, keeping N lines around each change; exclusive with changes_only")
          s.field "raw_lines", boolprop("keep one-line JSON bodies on one line")
          s.field "include_sensitive", boolprop("unredact credential header values")
        end
      end
    end
  end
end
