# `gori run decoder` — run a value through the Decoder engine's converter chain
# (the same engine behind the TUI Decoder tab): base64/hex/url/gzip/jwt/… encode,
# decode, hash and transform, composed left-to-right. Exposes the whole catalog to
# scripts, which previously only had the single-purpose `gori run jwt`.
module Gori
  module CLI
    module Run
      @[Subcommand("decoder", help: [
        {"decoder <chain>", "Encode/decode/hash via the Decoder engine (base64, hex, url, gzip …)"},
      ])]
      private def self.cmd_decoder(args : Array(String)) : Nil
        if args.first? == "list"
          cmd_decoder_list(args[1..])
          return
        end

        output_mode : Decoder::RenderAs? = nil
        input_flag : String? = nil
        format = :text

        positional = parse_args(args, "gori run decoder") do |p|
          p.banner = "Usage: gori run decoder <chain> [input] [options]\n\n" \
                     "Run INPUT through a left-to-right converter CHAIN (separators: > | ,).\n" \
                     "INPUT comes from the 2nd positional arg, --input, or STDIN (verbatim).\n\n" \
                     "Examples:\n" \
                     "  gori run decoder base64-decode SGVsbG8=\n" \
                     "  gori run decoder 'url-decode > base64-decode' %53%47%56%73%62%47%38%3D\n" \
                     "  printf hello | gori run decoder sha256\n" \
                     "  gori run decoder base64-decode --output hex <base64-of-binary>\n\n" \
                     "Run 'gori run decoder list' for every converter name."
          p.on("--input=STR", "Value to convert (else 2nd positional arg, else STDIN)") { |v| input_flag = once(input_flag, v, "--input") }
          p.on("-oMODE", "--output=MODE", "Render final bytes: auto (default) | text | base64 | hex") { |v| output_mode = parse_render_mode(v) }
          format_flag(p, [:text, :json], "Output: text (default) | json (per-step detail)") { |f| format = f }
        end

        usage_abort "gori run decoder: missing <chain> (e.g. 'base64-decode'; see 'gori run decoder list')" if positional.empty?
        usage_abort "gori run decoder: too many arguments (expected <chain> [input])" if positional.size > 2
        chain = positional[0]
        (msg = decoder_empty_chain_error(chain)) && usage_abort(msg)

        (msg = decoder_input_twice_error(input_flag, positional[1]?)) && usage_abort(msg)
        input_str = input_flag || positional[1]?
        input_str ||= read_stdin_fallback(STDIN, "gori run decoder", "input") unless STDIN.tty?
        usage_abort "gori run decoder: no input (pass it as an argument, --input, or via STDIN)" if input_str.nil?

        result = Decoder.run(Decoder.shared_registry, input_str.to_slice, chain)

        if format == :json
          puts decoder_json(result, output_mode)
        else
          if final_bytes = result.output
            rendered, render = Decoder.display(final_bytes, output_mode)
            write_decoder_output(STDOUT, rendered, render, STDOUT.tty?)
            decoder_render_note(render, output_mode).try { |n| STDERR.puts n }
          end
          report_convert_failure(result) unless result.ok?
        end
        # A broken chain exits non-zero in BOTH formats — the json branch previously always
        # exited 0, burying "ok":false (inconsistent with the text view + intercept acks).
        exit 1 unless result.ok?
      end

      private def self.write_decoder_output(io : IO, rendered : String,
                                            render : Decoder::RenderAs, terminal : Bool) : Nil
        # Neutralize ANSI/OSC on a live terminal for text. Piped output stays byte-exact —
        # the default job of this command is "give me the decoded bytes".
        rendered = CLI::Output.term_safe_multiline(rendered) if terminal && render.text?
        CLI::Output.write_value(io, rendered, terminal)
      end

      # A result that is not text is printed re-encoded, and base64-decoding `/w==` then prints
      # `/w==` with nothing to say it was decoded at all. Said on STDERR so the pipe is unchanged;
      # nil when the bytes were text or `--output` asked for the form.
      def self.decoder_render_note(render : Decoder::RenderAs, output_mode : Decoder::RenderAs?) : String?
        return nil if output_mode || render.text?
        "gori run decoder: the result is not text, so it is shown as #{render.to_s.downcase} (--output text|hex|base64 picks the form)"
      end

      # The sentence `cmd_decoder` aborts with when `<chain>` holds no converter at all, or nil
      # to proceed. Split from the abort so the decision AND the message are spec-able, the same
      # split `list_leftover_error` documents.
      #
      # `Chain.run` treats a zero-token spec as the IDENTITY (which is right for it — the TUI's
      # empty chain box shows the input), so `gori run decoder '>' hello` printed `hello` and
      # exited 0: a chain the operator mistyped, reported as a decode that worked. The MCP
      # `decode` tool already refuses this exact shape rather than "reporting a phantom
      # 'success' that echoes the input back unchanged"; the CLI was the surface that did not.
      def self.decoder_empty_chain_error(chain : String) : String?
        return nil unless Decoder.parse_spec(chain).empty?
        "gori run decoder: <chain> has no converter tokens (separators are > | ,; " \
        "e.g. 'base64-decode > gunzip'; see 'gori run decoder list')"
      end

      # Both input forms at once is a mistake, not a precedence question: `--input` used to
      # win silently and the positional went nowhere. Split from the abort like
      # `decoder_empty_chain_error`, so the decision is spec-able.
      def self.decoder_input_twice_error(input_flag : String?, positional : String?) : String?
        return nil unless input_flag && positional
        "gori run decoder: input given twice (both --input and a 2nd positional argument)"
      end

      # STDERR line for the first non-Ok step, so a failing chain is diagnosable in
      # the text view (the JSON view carries the same via `failed_at` + step state).
      private def self.report_convert_failure(result : Decoder::ChainResult) : Nil
        i = result.failed_at
        return unless i
        s = result.steps[i]
        reason = s.state.unknown? ? "is not a known converter (see 'gori run decoder list')" : "failed"
        STDERR.puts "gori run decoder: step ##{i + 1} '#{s.token}' #{reason}#{s.error ? ": #{s.error}" : ""}"
      end

      private def self.decoder_json(result : Decoder::ChainResult, mode : Decoder::RenderAs?) : String
        JSON.build do |j|
          j.object do
            j.field "ok", result.ok?
            j.field "steps" do
              j.array do
                result.steps.each do |s|
                  j.object do
                    j.field "token", s.token
                    j.field "name", s.name
                    j.field "state", s.state.to_s.downcase
                    if o = s.output
                      # Intermediate steps render as-is (auto); only the FINAL output
                      # honors an explicit --output mode.
                      rendered, render = Decoder.display(o, nil)
                      j.field "render", render.to_s.downcase
                      j.field "output", rendered
                    end
                    j.field "error", s.error if s.error
                  end
                end
              end
            end
            if final_bytes = result.output
              # `display_utf8`, not `display`: this rendering goes inside a JSON string, and
              # `--output text` over binary would put raw bytes there — see its comment.
              rendered, render = Decoder.display_utf8(final_bytes, mode)
              j.field "render", render.to_s.downcase
              j.field "output", rendered
            end
            j.field "failed_at", result.failed_at.try(&.+(1))
          end
        end
      end

      private def self.parse_render_mode(v : String) : Decoder::RenderAs?
        case v.downcase
        when "auto"   then nil
        when "text"   then Decoder::RenderAs::Text
        when "base64" then Decoder::RenderAs::Base64
        when "hex"    then Decoder::RenderAs::Hex
        else               usage_abort "gori run decoder: invalid --output '#{v}' (auto|text|base64|hex)"
        end
      end

      private def self.cmd_decoder_list(args : Array(String)) : Nil
        format = :text
        parse_no_positionals(args, "gori run decoder list",
          "`decoder list` takes no positional arguments; to run a value through a chain use " \
          "`gori run decoder <chain> [input]`") do |p|
          p.banner = "Usage: gori run decoder list [options]\n\nList every converter (name, category, direction)."
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        registry = Decoder.shared_registry
        if format == :json
          puts(JSON.build do |j|
            j.array do
              registry.each do |c|
                j.object do
                  j.field "name", c.name
                  j.field "aliases", c.aliases
                  j.field "category", c.category.label
                  j.field "direction", c.direction.to_s.downcase
                  j.field "description", c.description
                  # Non-null when this build cannot run the converter (a saved chain that
                  # recurses, a native codec the build dropped). The NAME still resolves, which
                  # is the point — a listing that showed it as ordinary would send an operator
                  # to a step that fails later for a reason the listing already knew.
                  j.field "unusable", c.unusable if c.unusable
                end
              end
            end
          end)
        else
          decoder_list_lines(registry).each { |line| puts line }
        end
      end

      # The text listing, one row per converter. EVERY column is MEASURED, not fixed:
      # `quoted-printable-encode` is 23 chars and a saved chain's name is whatever the operator
      # typed, and a fixed 22 put those rows' columns one (or many) cells off the rest.
      #
      # The two columns behind it were left hard-coded when the name was measured, and the
      # category then outgrew its 11: `Category::Serialization`'s label is 13, so every
      # msgpack/cbor/java/viewstate/php/pickle row pushed its DIRECTION and DESCRIPTION two
      # cells right of the other seventy. `ljust(n)` is only a separator while the value is
      # SHORTER than n — measuring is what makes that true for a table whose contents grow.
      def self.decoder_list_lines(registry : Decoder::Registry) : Array(String)
        # The cells are built first and the widths measured off THEM, so what is measured is
        # what is printed. Measuring `direction.to_s` while padding `direction.to_s.downcase`
        # agrees only for as long as every spelling stays ASCII — the same latent mismatch
        # that broke the category column, one enum over.
        rows = registry.map { |c| {c.name, c.category.label, c.direction.to_s.downcase, c.description, c.unusable} }
        widths = {0, 1, 2}.map { |i| rows.max_of { |r| r[i].as(String).size } }
        rows.map do |(name, cat, dir, desc, unusable)|
          line = "#{name.ljust(widths[0])}  #{cat.ljust(widths[1])}  #{dir.ljust(widths[2])}  #{desc}"
          (u = unusable) && (line += "  [unusable: #{u}]")
          line
        end
      end
    end
  end
end
