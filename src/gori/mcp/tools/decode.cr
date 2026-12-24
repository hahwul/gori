require "json"
require "base64"
require "../../decoder"
require "../../jwt"

module Gori
  module MCP
    class Tools
      # Run a Decoder chain over caller-supplied bytes. Pure: no store, no network,
      # so it's a read tool (always exposed). A failed/unknown step is a tool-level
      # error; an unknown token also enumerates the registry so the model can retry.
      #
      # "Pure" is a CONTRACT this method has to enforce, not a property it inherits. `decode` is
      # in `UNBOUND_SAFE`, is not in `AGENT_ACTION_TOOLS`, and is never checked against
      # `@allow_actions` — it is reachable from `gori mcp --read-only` with no project bound.
      # The Decoder chain grammar now has an `exec:` step (#818), so without the refusal below
      # an agent could pass `exec:/bin/sh -c …` (no shell needed — `/bin/sh` IS the argv) and
      # get local code execution with the operator's privileges through the one tool documented
      # as running nothing. The other two hook seams are gated write tools that log an agent
      # action; this one stays pure instead.
      # Refuse a spec that would run an external command, or nil when it would not. Asked of the
      # REGISTRY, not scanned for the marker: a saved chain is callable by NAME, so `myenc` can
      # carry an `exec:` step with nothing in the token to say so. See `decoder`'s own comment
      # for why this tool is the one that has to refuse.
      private def exec_step_refusal(spec : String) : Result?
        return nil unless Decoder.chain_runs_commands?(Decoder.shared_registry, spec)
        Result.new(
          "this spec runs an external command ('exec:' step, possibly inside a saved chain) " \
          "and the decode tool never does — it is pure compute, exposed read-only. Run it " \
          "from the Decoder tab or `gori run decoder`, or configure it as a rewriter rule " \
          "(create_rule op=pipe) or a probe rule (create_probe_rule match_kind=exec), which " \
          "are gated writes the operator can see.", is_error: true)
      end

      @[Tool("decode", unbound: true, feature: "decoder")]
      private def decoder(h) : Result
        spec = str(h, "spec")
        return Result.new("missing required 'spec'", is_error: true) if spec.nil? || spec.strip.empty?
        # A spec that is only separators (">", ",", "|") parses to zero tokens, which
        # Chain.run treats as identity — reject it rather than reporting a phantom
        # "success" that echoes the input back unchanged.
        return Result.new("'spec' has no converter tokens (e.g. 'base64-decode > gunzip')", is_error: true) if Decoder.parse_spec(spec).empty?
        if bad = exec_step_refusal(spec)
          return bad
        end
        raw = required_str(h, "input", blank: true)

        input =
          if bool_arg(h, "input_base64", false)
            begin
              # The converter's own decoder, so the two agree: raw `Base64.decode` refused a
              # value with a leading space or a wrapped line that `spec: "base64-decode"` one
              # argument over would have taken.
              Decoder::Codecs.base64_decode(raw)
            rescue Decoder::DecoderError
              return Result.new("invalid 'input': input_base64 is set but the value is not valid base64", is_error: true)
            end
          else
            raw.to_slice
          end

        reg = Decoder.shared_registry
        result = Decoder.run(reg, input, bare_tokens_decode(reg, spec))

        if idx = result.failed_at
          step = result.steps[idx]
          msg = "decoder failed at step #{idx + 1} '#{step.token}': #{step.error || "failed"}"
          msg += " — available converters: #{reg.names.join(", ")}" if step.state.unknown?
          return Result.new(msg, is_error: true)
        end

        out_bytes = result.output || Bytes.empty
        text, mode = Decoder.display(out_bytes)
        # Bound the channel: Chain.run caps a step at 32 MiB, far too large to return
        # inline. Truncate on a byte budget and scrub so a split multibyte char can't
        # emit invalid UTF-8 into the JSON string; `output_bytes` keeps the true size.
        truncated = text.bytesize > DECODER_MAX_OUTPUT
        if truncated
          text = text.byte_slice(0, DECODER_MAX_OUTPUT).scrub
          # A split multibyte char scrubs to a 3-byte U+FFFD, which could put the cut up to
          # two bytes PAST the budget the field name promises. Drop it rather than exceed it.
          while text.bytesize > DECODER_MAX_OUTPUT
            text = text.rchop
          end
        end

        Result.new(JSON.build do |j|
          j.object do
            j.field "spec", spec
            j.field "output", text
            j.field "output_encoding", mode.to_s.downcase
            j.field "output_bytes", out_bytes.size
            j.field("output_truncated", true) if truncated
            j.field "steps" do
              j.array do
                result.steps.each do |s|
                  {converter: s.name, state: s.state.to_s.downcase}.to_json(j)
                end
              end
            end
          end
        end)
      end

      # The three spellings the catalog gives ONE direction, each mapped to the spelling that
      # undoes it. `-encode` is not the only one: `gunzip` sits beside `gzip` in the catalog
      # and `html-unescape` beside `html-escape`, so `decode{spec:"gzip"}` would otherwise
      # COMPRESS and `decode{spec:"html"}` ESCAPE — the same trap three families wide.
      INVERSE_SUFFIX = {"-encode" => "-decode", "-compress" => "-decompress", "-escape" => "-unescape"}

      # The encoders in the catalog named for what they DO rather than for which half of
      # a pair they are, so no suffix rule can reach them. Named here rather than given a
      # field on `Converter` that the other pairs would leave nil — and swept by a
      # spec (`spec/mcp/decode_tool_spec.cr`) that walks every Encode converter in the
      # registry, so an encoder added later with an inverse and no rule for it fails there
      # instead of going on encoding.
      INVERSE_NAME = {"raw-deflate" => "raw-inflate", "url-encode-all" => "url-decode", "html-encode-all" => "html-unescape"}

      # A token that spells one of these named a DIRECTION, whatever else it says, so it runs
      # as typed. Substring and not a suffix: `url-encode-all` and `gzip-compress`
      # both say which way they go without ending in the word.
      DIRECTION_WORDS = %w[encode decode compress decompress escape unescape]

      # The tool is named `decode`, but `base64`/`hex`/`url` are aliases of the ENCODE
      # converters (catalog.cr registers them on `base64-encode`, `hex-encode`, `url-encode`), so
      # `decode{spec:"base64", input:"aGVsbG8="}` — the most natural call anyone makes here —
      # double-ENCODED the value with isError:false. A note naming the trap did not help: an
      # agent read the plausible output and retried (#1554). So HERE a token that names no
      # direction and resolves to an encoder with a counterpart runs that counterpart instead.
      # Each token on its own, in the order written: `base64 > gunzip` and `base64 > gzip` both
      # decode base64 first. A direction the caller spelled (`base64-encode`, `gzip-compress`)
      # and a one-way transform (`shell-escape`) run as typed. The Decoder tab and `gori run
      # decoder` keep the catalog's meaning: their names promise no direction.
      private def bare_tokens_decode(reg : Decoder::Registry, spec : String) : String
        Decoder.parse_spec(spec).map do |tok|
          conv = reg[tok]?
          next tok unless conv && conv.direction.encode?
          # The token AS TYPED — an alias that already names its direction is not bare, and
          # neither is a canonical name spelled in full (`raw-deflate` names no direction word
          # but is the only way to reach raw-deflate compression).
          next tok if DIRECTION_WORDS.any? { |w| tok.downcase.includes?(w) }
          next tok if Decoder::Registry.normalize(tok) == conv.name
          Tools.inverse_of(reg, conv.name) || tok
        end.join(" > ")
      end

      # The converter that undoes `name`, or nil when this build has none. Asked of the
      # REGISTRY rather than derived from the name alone: the bare token is about to run as
      # that converter, so it has to exist and has to decode. A one-way transform has no
      # counterpart and runs as typed — there is no `shell-unescape` to run instead.
      #
      # A CLASS method, using no instance state: it is what the registry sweep in
      # `spec/mcp/decode_tool_spec.cr` walks the whole catalog through, and building a `Tools`
      # (and so a store) to ask a question about two strings would only make that spec harder
      # to keep.
      def self.inverse_of(reg : Decoder::Registry, name : String) : String?
        candidates = [] of String
        if named = INVERSE_NAME[name]?
          candidates << named
        end
        INVERSE_SUFFIX.each do |enc, dec|
          candidates << "#{name[0...-enc.size]}#{dec}" if name.ends_with?(enc)
        end
        candidates.each do |c|
          other = reg[c]?
          return other.name if other && other.direction.decode?
        end
        nil
      end

      # --- jwt workbench tools (pure compute; always exposed, not action-gated) ---
      # Shapes come from Jwt.decode_json / Jwt.attacks_json (jwt/present.cr) so they match
      # `gori run jwt --format json` byte-for-byte.

      @[Tool("jwt_decode", unbound: true, feature: "jwt")]
      private def jwt_decode_tool(h) : Result
        token = jwt_input(h)
        return Result.new("missing required 'token'", is_error: true) if token.nil? || token.strip.empty?
        t = token.strip
        return Result.new(Jwt::NOT_DECODABLE, is_error: true) unless Jwt.decodable?(t)
        Result.new(Jwt.decode_json(t))
      end

      # Every JWT tool's `token`, with a value pasted from a header (`Bearer <t>`) narrowed to its
      # token, as `gori run jwt` reads its argument.
      private def jwt_input(h) : String?
        str(h, "token").try { |t| Jwt.locate(t) }
      end

      @[Tool("jwt_encode", unbound: true, feature: "jwt")]
      private def jwt_encode_tool(h) : Result
        token = jwt_input(h).try(&.presence)
        raw_header = str(h, "header").try(&.presence)
        raw_payload = str(h, "payload").try(&.presence)
        # Need something to build from: a token to derive header+payload, or an explicit
        # header/payload to sign.
        if token.nil? && raw_header.nil? && raw_payload.nil?
          return Result.new("provide a 'token' to re-sign, or explicit 'header'/'payload' JSON", is_error: true)
        end
        # Supplying only 'payload' (or only 'header') must still produce a valid token:
        # default the missing half to an empty object so Jwt.encode can force `alg` into the
        # header. The old code defaulted to "" and then blamed "invalid header JSON" for a
        # header the caller never touched.
        header = raw_header || (token ? Jwt.header_json(token.strip) : "{}")
        alg = str(h, "alg") || "HS256"
        # `secret` and `key` fill the SAME engine slot; the alg decides how it is read. Both
        # present would silently pick one, so refuse rather than sign with the wrong material.
        secret = str(h, "secret") || ""
        pem = str(h, "key").try(&.presence)
        if pem && !secret.empty?
          return Result.new("'secret' and 'key' are two names for the same key — pass one", is_error: true)
        end
        if pem
          # MCP is a lower-trust boundary than the interactive/CLI workbenches: resolving a
          # caller's path here would lend a read-only client gori's host-file authority and
          # turn jwt_encode into a signing oracle. A string carrying the PEM marker stays on
          # Asym.pem_for's inline branch, so no spelling accepted here can reach File.read.
          unless pem.includes?("-----BEGIN")
            return Result.new("key: jwt_encode accepts inline PEM only; file paths are not allowed", is_error: true)
          end
          # The HS256 default would HMAC with the PEM's own text.
          unless str(h, "alg")
            return Result.new("'key' needs 'alg': RS/PS/ES/EdDSA to sign with it, or HS256 for algorithm confusion", is_error: true)
          end
          secret = pem
        end
        # `set` patches individual claims (`role=admin`), the same knob as `gori run jwt --set`.
        # `payload` replaces the claims wholesale, so the two are mutually exclusive — a `set` on
        # top of a wholesale `payload` would depend on order.
        sets = str_list(h, "set")
        if raw_payload && !sets.empty?
          return Result.new("'payload' and 'set' are mutually exclusive", is_error: true)
        end
        # Asked for by name rather than defaulted: a forgotten key and the empty key sign alike.
        if alg.starts_with?("HS") && !present?(h, "secret") && pem.nil?
          return err("#{alg} signs with 'secret', and none was given (\"\" is the empty secret; alg:\"none\" leaves the token unsigned)",
            "INVALID_ARGUMENT", field: "secret")
        end
        begin
          # A token's claims come through `signing_payload`, which refuses a payload segment it
          # cannot read rather than answer "" — `set` would otherwise re-sign `{}` plus the
          # patch and drop every other claim (#1169).
          payload = raw_payload || (token ? Jwt.signing_payload(token) : "{}")
          payload = Jwt.patch_payload(payload, sets) unless sets.empty?
          signed = Jwt.encode(header, payload, alg, secret)
        rescue ex : Jwt::ForgeError
          return Result.new(ex.message || "invalid input", is_error: true)
        end
        return Result.new({token: signed, alg: alg}.to_json) unless alg.starts_with?("HS") && secret.empty?
        # A client that fills every property it was shown sends "" for a key it does not have.
        Result.new({token: signed, alg: alg, note: "signed with the empty secret"}.to_json)
      end

      @[Tool("jwt_attacks", unbound: true, feature: "jwt")]
      private def jwt_attacks_tool(h) : Result
        token = jwt_input(h)
        return Result.new("missing required 'token'", is_error: true) if token.nil? || token.strip.empty?
        attacks = begin
          Jwt.attacks(token.strip, str(h, "public_key").try(&.presence))
        rescue ex : Jwt::ForgeError
          return Result.new("public_key: #{ex.message}", is_error: true)
        end
        if attacks.empty?
          return Result.new("not a 2- or 3-segment JWS — no payloads generated (an encrypted JWE has no " \
                            "claims to tamper with and no signature to strip)", is_error: true)
        end
        items_result(Jwt.attacks_json(attacks))
      end

      # Verify is its own tool rather than a flag on jwt_decode: decoding is pure and needs
      # nothing, verifying needs key material, and folding them would make every decode call
      # look like it might be checking a signature when it never was.
      @[Tool("jwt_verify", unbound: true, feature: "jwt")]
      private def jwt_verify_tool(h) : Result
        token = jwt_input(h)
        return Result.new("missing required 'token'", is_error: true) if token.nil? || token.strip.empty?
        secret = str(h, "secret")
        pem = str(h, "key").try(&.presence)
        # An explicit `secret: ""` names the empty secret, so beside a `key` it conflicts too.
        if pem && secret
          return Result.new("'secret' and 'key' are two names for the same key — pass one", is_error: true)
        end
        # Naming no key used to check the EMPTY secret and answer a bare `verified: false`, which
        # an agent reads as "wrong key". An explicit `secret: ""` still means the empty secret.
        if secret.nil? && pem.nil?
          return Result.new("jwt_verify needs 'secret' (HMAC) or 'key' (PEM) — pass secret:\"\" to check " \
                            "the empty secret", is_error: true)
        end
        begin
          Result.new(Jwt.verify_json(Jwt.verify(token.strip, Jwt.key_material(secret || "", pem))))
        rescue ex : Jwt::ForgeError
          Result.new(ex.message || "invalid key", is_error: true)
        end
      end

      @[Tool("jwt_crack", unbound: true, feature: "jwt")]
      private def jwt_crack_tool(h) : Result
        token = jwt_input(h)
        return Result.new("missing required 'token'", is_error: true) if token.nil? || token.strip.empty?
        inline = str_list(h, "secrets")
        wordlist = str(h, "wordlist").try(&.presence)
        if inline.empty? && wordlist.nil?
          return Result.new("provide 'secrets' and/or 'wordlist'", is_error: true)
        end
        if why = wordlist.try { |w| wordlist_stream_refusal(w) }
          return Result.new(why, is_error: true)
        end
        Result.new(Jwt.crack(token, SecretCrack::Candidates.new(inline, wordlist), stop: cancel_signal).to_json)
      rescue ex : Gori::Error
        Result.new(ex.message || "crack failed", is_error: true)
      end

      # The tools/list schemas for the decoder / JWT tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_decode_tools(j : JSON::Builder) : Nil
        tool j, "decode",
          "Run a Decoder chain (encode/decode/hash/compress) over `input`. Pure transform: no " \
          "network, no state. A BARE format name DECODES (`base64`, `hex`, `url`, `gzip`, " \
          "`html`); spell `base64-encode` etc. to encode. Covers base64/url/hex, compression, " \
          "java/dotnet/php/pickle deserialization (pickle never executed), jwt-decode, hashes " \
          "and text escapes. An unknown token returns the full list." do |s|
          s.field "input", strprop("value to transform (UTF-8 unless input_base64)"), required: true
          s.field "spec", strprop("tokens separated by '>', '|' or ',', applied left-to-right, e.g. 'base64-decode > gunzip'. Reply `steps[].converter` shows what each token resolved to. 'exec:' steps are refused"), required: true
          s.field "input_base64", boolprop("`input` is base64 of raw bytes (binary input)")
        end

        tool j, "jwt_decode",
          "Decode a JWT without verifying it (jwt_verify does that). Pure transform. Branch on " \
          "`type`: JWS -> {alg, header, payload, signature, signed}; JWE -> {alg, enc, kid, " \
          "header, payload:null, encrypted:true, ...}, NOT decrypted. A malformed token stays " \
          "JWS with a `note`; past three segments also `extra_segments` (data smuggled after a " \
          "JWS, which jwt_verify refuses)." do |s|
          s.field "token", strprop("JWS (header.payload[.signature]) or JWE (5 parts)"), required: true
        end

        tool j, "jwt_verify",
          "Check whether a JWT's OWN signature verifies under a supplied key, always using the " \
          "alg the TOKEN declares. Pure compute. Returns {alg, verified, code, reason, caveat}. " \
          "verified:false is an ANSWER with a `code`: another key may succeed only after " \
          "signature_mismatch or key_mismatch (wrong key type/size for the alg); no key helps " \
          "after signature_malformed, unsigned (alg=none or no signature), alg_unsupported, " \
          "no_alg, jwe, extra_segments or malformed. code is null when verified; caveat " \
          "alg_confusion marks an HS* token verified with a PEM as secret (only an " \
          "algorithm-confusion-vulnerable server accepts it)." do |s|
          s.field "token", strprop("the JWT to check"), required: true
          s.field "secret", strprop("HMAC secret for HS256/384/512; \"\" checks the empty secret")
          s.field "key", strprop("PEM for RS/PS/ES/EdDSA (public key, certificate or private key), inline or a .pem path. Exclusive with 'secret'")
          s.requires_one_of "secret", "key"
        end

        tool j, "jwt_crack",
          "Find an HS256/HS384/HS512 JWT secret offline. Inline candidates first, then the " \
          "wordlist. Refuses unsigned/asymmetric tokens. Returns {found, secret?, tried}." do |s|
          s.field "token", strprop("signed HMAC JWT"), required: true
          s.field "secrets", strarrprop("inline candidate secrets, in order")
          s.field "wordlist", strprop("file path or saved wordlist name")
          s.requires_one_of "secrets", "wordlist"
        end

        tool j, "jwt_encode",
          "Re-sign a JWT: header + payload from `token` (or `header`/`payload` overrides), " \
          "`alg` FORCED into the header, signed with `secret` (HS*), the PEM private `key` " \
          "(RS/PS/ES/EdDSA) or nothing (`none`). No keys are generated. Returns {token, alg}." do |s|
          s.field "token", strprop("JWT to take header + payload from")
          s.field "header", strprop("header JSON object (overrides the token's)")
          s.field "payload", strprop("payload JSON (replaces the token's wholesale; exclusive with 'set')")
          s.field "set", strarrprop("claim patches \"key=value\" (value is JSON if it parses, else a string). Exclusive with 'payload'")
          s.field "alg", enumprop("signing algorithm (default HS256)", Gori::Jwt::ALGS)
          s.field "secret", strprop("HMAC secret, required for HS*; \"\" signs with the empty one")
          s.field "key", strprop("inline PEM PRIVATE key for RS/PS/ES/EdDSA; file paths are refused. Needs 'alg'. Exclusive with 'secret'")
          s.requires_one_of "token", "header", "payload"
        end

        tool j, "jwt_attacks",
          "Generate testing payloads from a JWT: alg:none variants, signature strip, weak-secret " \
          "HS256 re-signs, header injection (kid traversal/SQLi, jku/x5u/jwk), and with " \
          "`public_key` the algorithm-confusion family. Pure transform. Returns {items:[{name, " \
          "category, note, token, verified}]}. A JWE yields nothing." do |s|
          s.field "token", strprop("the JWT"), required: true
          s.field "public_key", strprop("server's PUBLIC key (PEM key or certificate, inline or .pem path) for algorithm confusion; RS*/PS*/ES*/EdDSA tokens only")
        end
      end
    end
  end
end
