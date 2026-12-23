# `gori run compare` — diff two flows' request or response (the CLI counterpart of
# the TUI's Comparer tab). `Repeater::MessageDiff` builds the lines and the rows. The Comparer
# shares its line split and LCS diff but not yet its JSON re-indent, so a one-line JSON body is
# one row there and one row per member here (`--raw-lines` gives the Comparer's lines).
module Gori
  module CLI
    module Run
      @[Subcommand("compare", help: [
        {"compare <a> <b>", "Diff two flows' request or response (unified diff)"},
      ])]
      private def self.cmd_compare(args : Array(String)) : Nil
        proj = ProjectFlags.new
        pane = :response
        changes_only = false
        raw_lines = false
        context : Int64? = nil
        format = :text
        positional = [] of String
        redaction = RedactFlags.new

        parser = option_parser("gori run compare") do |p|
          p.banner = "Usage: gori run compare <id-a> <id-b> [options]\n\n" \
                     "Diff two flows' request or response (default: response)."
          project_options(p, proj, "read")
          p.on("--pane=PANE", "What to diff: request | response (default: response)") do |v|
            case got = compare_pane(v)
            in Symbol then pane = got
            in String then abort "gori run compare: #{got}"
            end
          end
          p.on("--changes-only", "Only print added/removed lines (omit unchanged context)") { changes_only = true }
          p.on("--context=N", "Collapse unchanged runs, keeping N lines around each change (without the flag nothing is folded; --context= alone keeps #{Repeater::Diff::FOLD_CONTEXT})") do |v|
            case got = compare_context(v)
            in Int64  then context = got
            in String then abort "gori run compare: #{got}"
            end
          end
          raw_lines_option(p) { raw_lines = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
          redact_options(p, redaction)
          p.unknown_args { |before, after| positional = before + after }
        end
        parser.parse(args)

        abort "gori run compare: need two flow ids\n#{parser}" if positional.size < 2
        abort "gori run compare: too many arguments (expected two flow ids, got: #{positional.join(" ")})" if positional.size > 2
        id_a = positional[0].to_i64? || abort("gori run compare: invalid flow id '#{positional[0]}'")
        id_b = positional[1].to_i64? || abort("gori run compare: invalid flow id '#{positional[1]}'")

        project = resolve_read_project(proj.name, proj.db)
        detail_a, detail_b, choice = with_store(project, read_only: true) do |store|
          {store.get_flow(id_a), store.get_flow(id_b), redact_choice(store, redaction)}
        end
        not_found_abort("gori run compare", "no flow ##{id_a}", format) unless detail_a
        not_found_abort("gori run compare", "no flow ##{id_b}", format) unless detail_b

        abort "gori run compare: --changes-only and --context are mutually exclusive" if changes_only && context
        abort "gori run compare: #{choice.error}" if choice.error
        shown_a, shown_b, reports = compare_redaction(detail_a, detail_b, choice.matcher)
        if redaction.preview?
          print_redact_preview(reports, choice, "compare")
          return
        end

        captured, shown = compare_messages({detail_a, detail_b}, reports.empty? ? nil : {shown_a, shown_b}, pane, raw_lines)
        # A body the capture cap already cut is a stored PREFIX, so matching prefixes are not
        # matching bodies — the same rule MCP `compare_flows` applies (`source_truncated`).
        cut_sides = [] of String
        cut_sides << "a" if detail_a.body_truncated?(pane)
        cut_sides << "b" if detail_b.body_truncated?(pane)
        full_diff = shown.rows
        folded = if changes_only
                   full_diff.reject { |dl| dl.kind == Repeater::DiffKind::Same }.map { |dl| Repeater::Diff::Folded.new(dl, 0) }
                 elsif n = context
                   Repeater::Diff.fold(full_diff, n)
                 else
                   full_diff.map { |dl| Repeater::Diff::Folded.new(dl, 0) }
                 end

        emit_compare_result(id_a, id_b, pane, folded, captured.change_count, captured.truncated?, cut_sides, format, shown,
          Repeater::ExchangeMeta.of(detail_a.row), Repeater::ExchangeMeta.of(detail_b.row))
        redact_notes(reports, choice, "compare")
      end

      # Both flows through the profile `show` uses (`--redact`, or the project's default), so a
      # diff never prints a body value `show` would hide. No matcher, no reports.
      private def self.compare_redaction(a : Store::FlowDetail, b : Store::FlowDetail,
                                         matcher : Redact::Matcher?) : {Store::FlowDetail, Store::FlowDetail, Array({Int64?, Redact::Report})}
        return {a, b, [] of {Int64?, Redact::Report}} unless matcher
        clean_a, report_a = Redact::Wire.flow(a, matcher)
        clean_b, report_b = Redact::Wire.flow(b, matcher)
        {clean_a, clean_b, [{a.row.id.as(Int64?), report_a}, {b.row.id.as(Int64?), report_b}]}
      end

      # `--pane` value → the pane Symbol, or the error text naming what was typed (#1786).
      private def self.compare_pane(v : String) : Symbol | String
        case v.strip.downcase
        when "request"  then :request
        when "response" then :response
        else                 "--pane must be request or response (got #{v.inspect})"
        end
      end

      # `--context` value → the fold context, or the error text naming what was typed (#1786).
      # An empty value keeps the default fold context; negatives are refused (#1691).
      private def self.compare_context(v : String) : Int64 | String
        return Repeater::Diff::FOLD_CONTEXT.to_i64 if v.strip.empty?
        n = v.to_i64?
        return "--context must be a number (got #{v.inspect})" unless n
        return "--context must be >= 0 (got #{n})" if n < 0
        n
      end

      # {the captured pair compared, the comparison whose rows are printed}. The count and the
      # verdict describe the captured bytes; under a redaction profile the rows are the sanitized
      # copies' diff, as in MCP `compare_flows`. The copies are redacted BEFORE any re-indent, so
      # the profile's rules see the body they were written for.
      private def self.compare_messages(captured : {Store::FlowDetail, Store::FlowDetail},
                                        redacted : {Store::FlowDetail, Store::FlowDetail}?,
                                        pane : Symbol, raw : Bool) : {Repeater::MessageDiff::Comparison, Repeater::MessageDiff::Comparison}
        full = Repeater::MessageDiff.compare(compare_side(captured[0], pane), compare_side(captured[1], pane), raw: raw)
        return {full, full} unless redacted
        shown = Repeater::MessageDiff.compare(compare_side(redacted[0], pane), compare_side(redacted[1], pane),
          raw: raw, expand: full.layout.reindented?)
        {full, shown.standing_for(full)}
      end

      private def self.compare_side(d : Store::FlowDetail, pane : Symbol) : Repeater::MessageDiff::Side
        if pane == :request
          Repeater::MessageDiff::Side.new(d.request_head, d.request_body)
        else
          Repeater::MessageDiff::Side.decoded(d.response_head, d.response_body, d.error)
        end
      end

      # `--raw-lines`, spelled once for `compare` and the two `repeater … --diff` commands.
      private def self.raw_lines_option(p : OptionParser, prefix : String = "", &block : -> Nil) : Nil
        p.on("--raw-lines", "#{prefix}Compare JSON bodies line by line as they are. By default two JSON bodies are re-indented first when at least one is on a single line; only whitespace between tokens changes") { block.call }
      end

      private def self.emit_compare_result(id_a : Int64, id_b : Int64, pane : Symbol,
                                           diff : Array(Repeater::Diff::Folded), change_count : Int32,
                                           line_capped : Bool, cut_sides : Array(String), format : Symbol,
                                           shown : Repeater::MessageDiff::Comparison,
                                           meta_a : Repeater::ExchangeMeta,
                                           meta_b : Repeater::ExchangeMeta) : Nil
        truncated = line_capped || !cut_sides.empty?
        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "flow_id_a", id_a
              j.field "flow_id_b", id_b
              j.field "pane", pane.to_s
              j.field "changed_lines", change_count
              # `changed_lines: 0` over a cut comparison means "none in what was compared", so
              # the equality claim is its own field and is never true there (MCP's shape).
              j.field "identical", change_count == 0 && !truncated
              j.field "truncated", truncated
              shown.emit_layout(j, "--raw-lines")
              unless cut_sides.empty?
                j.field "source_truncated" { j.array { cut_sides.each { |side| j.string side } } }
              end
              j.field "meta" { emit_compare_meta(j, meta_a, meta_b) }
              j.field "diff" do
                j.array do
                  diff.each do |f|
                    j.object do
                      if line = f.line
                        j.field "kind", line.kind.to_s.downcase
                        j.field "text", line.text
                      else
                        # A folded run is a ROW in the diff, not a gap in it: an agent reading
                        # this must be able to tell "3 identical lines here" from "nothing here".
                        j.field "kind", "fold"
                        j.field "hidden", f.hidden
                      end
                    end
                  end
                end
              end
            end
          end)
        else
          STDERR.puts "— #{pane} diff: flow ##{id_a} vs ##{id_b} —"
          STDERR.puts "A: #{meta_a.line}   B: #{meta_b.line}"
          if d = Repeater::ExchangeMeta.delta(meta_a, meta_b)
            STDERR.puts d
          end
          print_folded_diff(diff)
          shown.note("--raw-lines").try { |note| STDERR.puts "(#{note})" }
          if change_count > 0 && shown.change_count == 0
            STDERR.puts "(the change is hidden by the redaction — --no-redact shows it)"
          end
          if line_capped
            STDERR.puts "(truncated to #{Repeater::Diff::MAX_LINES} lines/side — later lines were not compared)"
          end
          unless cut_sides.empty?
            STDERR.puts "(the capture cap cut the stored #{pane} body of #{cut_sides.map { |side| side == "a" ? "##{id_a}" : "##{id_b}" }.join(" and ")} — only its stored prefix was compared)"
          end
          STDERR.puts compare_verdict(change_count, truncated)
        end
      end

      # The last line of the text form. A cut comparison with no change in what WAS compared
      # says exactly that, never a bare "no differences" (#1162).
      def self.compare_verdict(change_count : Int32, truncated : Bool) : String
        return "#{Gori.plural(change_count, "line")} changed" if change_count > 0
        truncated ? "no differences in the compared part — the rest is unknown" : "no differences"
      end

      private def self.emit_compare_meta(j : JSON::Builder, a : Repeater::ExchangeMeta,
                                         b : Repeater::ExchangeMeta) : Nil
        j.object do
          {"a" => a, "b" => b}.each do |name, m|
            j.field name do
              j.object do
                j.field "status", m.status
                j.field "size", m.size
                j.field "duration_us", m.duration_us
              end
            end
          end
          j.field "delta", Repeater::ExchangeMeta.delta(a, b)
        end
      end
    end
  end
end
