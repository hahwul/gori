require "uri"
require "./rule"
require "./secrets"

module Gori
  module Probe
    module Passive
      # An Azure Storage SAS token that grants more than one file (category "infoleak"). A shared
      # access signature is the credential: whoever holds the URL has its rights until it expires, with
      # no log-in and no way to revoke it short of rotating the account key. Handing a page a token
      # for ONE blob is the intended use. Handing it one for the whole container or account, with
      # write, delete or list in it, is how Microsoft lost 38 TB in 2023.
      #
      # The token says what it grants, so the judgment reads its own fields: `sr=c` (container),
      # `sr=s` (share), `sr=d` (directory) or `ss`+`srt` (the account), and the letters of `sp`.
      #   * High: delete, or write together with list, or any write over the account;
      #   * Medium: write or list alone;
      #   * nothing: read alone, one blob or file (`sr=b`, `sr=f`), a token already expired, and one
      #     whose rights sit in a stored policy (`si=` with no `sp`).
      #
      # Read from the request's own URL, unless Azure refused it, and from the body. Evidence is the scope, the rights and the
      # expiry, never the signature.
      class AzureSasOverbroad < Rule
        def info : RuleInfo
          RuleInfo.new("azure_sas_overbroad", "Over-permissive Azure SAS token",
            "Flags an Azure Storage SAS token in a URL or body that lets its holder write, delete or list a whole container, share or account.",
            Category::INFOLEAK)
        end

        # The signature is an HMAC-SHA256 in base64, with its `+`, `/` and `=` percent-encoded or not.
        # `\b` would miss the one behind a `\u0026`.
        class_getter signature : Regex { Utf8.tolerant(/(?<![A-Za-z_\-])sig=(?:[A-Za-z0-9+\/]|%2[BbFf]){43}(?:=|%3[Dd])/) }
        class_getter version : Regex { /\A\d{4}-\d{2}-\d{2}\z/ }

        # A token is some 200 bytes, a user delegation one 400.
        WINDOW     = 700
        MAX_TOKENS =  16

        RIGHTS = {'r' => "read", 'a' => "add", 'c' => "create", 'w' => "write", 'd' => "delete", 'x' => "delete version",
                  'l' => "list", 'p' => "permissions", 'o' => "ownership"}
        SCOPES = {"c" => "container", "s" => "share", "d" => "directory"}

        def check(ctx : Context, acc : Array(Detection)) : Nil
          target = ctx.req.target
          if (qi = target.byte_index('?')) && target.includes?("sig=") && !ctx.response.try(&.status.in?(401, 403))
            judge(ctx, acc, Utf8.subject(target.byte_slice(qi + 1)))
          end
          return unless ctx.response && (text = ctx.client_body_text || ctx.body_text) && ctx.sieve.may?(AzureSasOverbroad.signature)
          seen = 0
          text.scan(AzureSasOverbroad.signature) do |m|
            judge(ctx, acc, token_around(text, m.byte_begin(0), m.byte_end(0)))
            break if (seen += 1) >= MAX_TOKENS
          end
        end

        private def judge(ctx : Context, acc : Array(Detection), query : String) : Nil
          fields = {} of String => String
          # The way a connection string names the whole query.
          query.lchop("SharedAccessSignature=").split('&') do |pair|
            name, _, value = pair.partition('=')
            fields[name] = URI.decode(value).scrub unless fields.has_key?(name)
          end
          return unless fields["sig"]? && fields["sv"]?.try(&.matches?(AzureSasOverbroad.version))
          return unless (scope = scope_of(fields)) && (rights = fields["sp"]?)
          return if expired?(ctx, fields["se"]?)
          return unless severity = severity_of(scope, rights)
          names = rights.each_char.compact_map { |c| RIGHTS[c]? }.to_a.uniq!.join('+')
          evidence = "#{scope} token: #{names}"
          fields["se"]?.try { |se| evidence += " until #{evidence_text(se, 10)}" }
          return if acc.any? { |d| d.code == "azure_sas_overbroad" && d.evidence == evidence }
          acc << Detection.new("azure_sas_overbroad", Category::INFOLEAK, ctx.host, ctx.url,
            "Azure SAS token grants more than one file", severity, evidence, ctx.fid)
        end

        private def scope_of(fields : Hash(String, String)) : String?
          return "account" if fields["ss"]? && fields["srt"]?
          fields["sr"]?.try { |sr| SCOPES[sr]? }
        end

        private def severity_of(scope : String, rights : String) : Store::Severity?
          writes = rights.each_char.any?(&.in?('w', 'c', 'a', 'p', 'o'))
          return Store::Severity::High if rights.each_char.any?(&.in?('d', 'x')) || (writes && (scope == "account" || rights.includes?('l')))
          Store::Severity::Medium if writes || rights.includes?('l')
        end

        # At the time of the capture: the finding is about a token that worked then.
        private def expired?(ctx : Context, value : String?) : Bool
          return false unless value
          ctx.once!
          date = value.size == 10 ? "#{value}T00:00:00Z" : value.sub(/(T\d\d:\d\d)Z\z/, "\\1:00Z")
          Time.parse_rfc3339(date) < Time.unix_ms(ctx.row.created_at // 1000)
        rescue Time::Format::Error | ArgumentError
          false
        end

        # The query string a signature stands in, whose fields come in any order. A page escapes the `&`.
        private def token_around(text : String, from : Int32, to : Int32) : String
          bytes = text.to_slice
          start = {from - WINDOW, 0}.max
          before = plain(bytes[start, from - start])
          after = plain(bytes[to, {WINDOW, bytes.size - to}.min])
          first = before.to_slice.rindex { |b| edge?(b) }.try(&.+(1)) || 0
          last = after.to_slice.index { |b| edge?(b) } || after.bytesize
          "#{before.byte_slice(first)}#{String.new(bytes[from, to - from])}#{after.byte_slice(0, last)}"
        end

        # A byte no query string holds: the quotes, the blank or the bracket around the URL, its `?`, the
        # `;` of a connection string.
        private def edge?(byte : UInt8) : Bool
          byte <= 0x20 || byte.unsafe_chr.in?('"', '\'', '`', '<', '>', '\\', '?', ';', '{', '}', '(', ')')
        end

        private def plain(bytes : Bytes) : String
          Utf8.text(bytes).gsub(/&amp;|\\u0026|&#38;|&#x26;/, "&")
        end
      end
    end
  end
end
