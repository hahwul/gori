require "uri"
require "./json_objects"
require "./rule"
require "./sent"

module Gori
  module Probe
    module Passive
      # The client names a file, and the server answers with a signed address of a storage service for exactly
      # that name: `{"key":"uploads/48213/a.png"}` for `https://acme-media.s3.amazonaws.com/uploads/48213/a.png?X-Amz-…`.
      # The signature is the only lock there is, and the server turns it for whatever it is asked: another
      # user's file, one that is overwritten, or the whole list with an empty name. Low: whether the server
      # compares the name with its user is what to try.
      #
      # The value has to be the WHOLE name of the object. A file name that the server puts behind a folder or an
      # id of its own (`uploads/48213/8c1f….png`) is not one, nor is one with a random part, which nobody can
      # guess for the files of others. An address that the client sends signed already is only an echo.
      class SignedUrlClientKey < Rule
        def info : RuleInfo
          RuleInfo.new("signed_url_client_key", "Client names the file of a signed storage URL",
            "Flags a response with a signed S3, Google Cloud Storage, Azure, OSS, COS or CloudFront URL whose whole object name the request had sent.",
            Category::INFOLEAK)
        end

        MARKS = "X-Amz-Signature|X-Goog-Signature|AWSAccessKeyId|GoogleAccessId|OSSAccessKeyId|x-oss-signature|q-signature|Key-Pair-Id"
        # On the `=`, which few stylesheets and JSON answers have, with the names looked back for.
        class_getter gate : Regex { Utf8.tolerant(/=(?<=#{MARKS.gsub("|", "=|")}=|[?&;]sig=|\\u0026sig=)/) }
        # Group 1 is the host, 2 the path. JSON may write a `/` as `\/` and an `&` as `\u0026`.
        class_getter address : Regex { Utf8.tolerant(/https?:(?:\\?\/){2}([\w.\-]{4,253}(?::\d{1,5})?)((?:\\?\/(?:[^\s"'<>?\\\/])*+)++)\?(?=[^\s"'<>?]{0,4096}?(?:#{MARKS}|sig)=)/) }
        # The fields of an upload form that the server signed.
        class_getter form_gate : Regex { Utf8.tolerant(/"(?:x-amz-signature|x-goog-signature|awsaccesskeyid|ossaccesskeyid)"\s{0,4}:/i) }
        class_getter form_mark : Regex { /\A(?:x-amz-signature|x-goog-signature|awsaccesskeyid|ossaccesskeyid)\z/i }

        # A service whose path opens with the bucket, or with the container.
        class_getter bucket_first : Regex { /\As3[.\-][a-z0-9.\-]*\z|\A(?:storage|storage\.cloud)\.google(?:apis)?\.com\z|\.blob\.core\.(?:windows\.net|chinacloudapi\.cn|usgovcloudapi\.net)\z|\A[0-9a-f]{32}(?:\.[a-z]{2,3})?\.r2\.cloudflarestorage\.com\z|\Aminio\b|\A(?:\d{1,3}\.){3}\d{1,3}\z|\A[a-z]{3}\d\.digitaloceanspaces\.com\z/ }
        class_getter azure : Regex { /\.(?:blob|file|dfs)\.core\./ }

        # A name that says what it is: with a folder, or with the ending of a file.
        class_getter named : Regex { /\/[^\/]|\.[A-Za-z][A-Za-z0-9]{0,7}\z/ }
        # A UUID, a digest, an id of random letters and digits: `IMG20261230123456` and a time are none. What
        # `Math.random()` gives is one: `jc83dyntv9n`, `9f3ac21b`, `0.7715302941` and the few letters behind a time.
        class_getter random : Regex { /[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}|(?<![A-Za-z0-9])(?=[A-Za-z0-9]{16})(?:\d*+(?:[A-Za-z]++\d++){2}[A-Za-z]|[A-Za-z]*+(?:\d++[A-Za-z]++){2}\d)|(?<![A-Za-z0-9])(?=[A-Za-z0-9]{10})(?![A-Za-z0-9]{0,64}[a-z]{4})(?:\d*+(?:[A-Za-z]++\d++){3}[A-Za-z]|[A-Za-z]*+(?:\d++[A-Za-z]++){3}\d)|(?<![A-Za-z0-9])(?=[a-z0-9]{7})(?:(?:[a-z]++\d++){2}[a-z]|(?:\d++[a-z]++){2}\d)|(?<!\d)1\d{12}[_\-.]?(?=[a-z0-9]{5})(?![a-z0-9]{0,64}[a-z]{4})(?:[a-z]++\d++[a-z]|\d*[a-z]++\d++[a-z])|(?<!\d)0\.\d{10}/ }

        # What a name is made of when it is written by a person: a word, a number, letters in a row.
        class_getter part : Regex { /[A-Z]?[a-z]+|[A-Z]+(?![a-z])|\d+/ }

        MAX_ADDRESSES =   16
        LONGEST_KEY   = 1024

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..399).includes?(resp.status) && (app = ctx.app) && app.input_text
          text = answer(ctx, resp)
          form = text.nil? && form?(ctx)
          return unless text || form
          found = form ? signed_forms(ctx, app) : signed_urls(text || "", app)
          return if found.empty?
          acc << Detection.new("signed_url_client_key", Category::INFOLEAK, ctx.host, ctx.url,
            "Server signs a storage URL for the name the client sends", Store::Severity::Low, found.uniq!.first(3).join(", "), ctx.fid)
        end

        private def signed_urls(text : String, app : Context) : Array(String)
          found = [] of String
          seen = 0
          text.scan(SignedUrlClientKey.address) do |m|
            break if (seen += 1) > MAX_ADDRESSES
            host = m[1].downcase.partition(':')[0]
            next unless signs?(host, text, m.byte_end(0))
            keys = keys(host, m[2])
            next unless input = app.inputs.find { |sent| named?(sent.value, keys) }
            found << "#{evidence_text(input.name, 32)} (#{input.where}): #{evidence_text(keys[0], 80)} on #{host}"
          end
          found
        end

        private def form?(ctx : Context) : Bool
          return false if ctx.html? || ctx.js? || !ctx.sieve.may?(SignedUrlClientKey.form_gate)
          ctx.body_text.try { |text| SignedUrlClientKey.form_gate.matches?(text) } || false
        end

        # `{"url":"https://b.s3.amazonaws.com/","fields":{"key":"cv/ann.pdf","Policy":"…","X-Amz-Signature":"…"}}`
        private def signed_forms(ctx : Context, app : Context) : Array(String)
          found = [] of String
          seen = 0
          JsonObjects.each(ctx.body_text || "") do |members|
            if members.any? { |member| SignedUrlClientKey.form_mark.matches?(member.key) } && (key = members.find(&.key.compare("key", case_insensitive: true).zero?))
              seen += 1
              keys = [key.value.lchop('/')]
              app.inputs.find { |sent| named?(sent.value, keys) }.try do |input|
                found << "#{evidence_text(input.name, 32)} (#{input.where}): #{evidence_text(keys[0], 80)} in an upload form"
              end
            end
            found.size < 3 && seen < MAX_ADDRESSES
          end
          found
        end

        # What an API answers with, or where it sends the browser on.
        private def answer(ctx : Context, resp : Proxy::Codec::RawResponse) : String?
          if location = resp.headers.get?("Location")
            location = Utf8.subject(location)
            return location if SignedUrlClientKey.gate.matches?(location)
          end
          return if ctx.html? || ctx.js? || !ctx.sieve.may?(SignedUrlClientKey.gate)
          ctx.body_text.try { |text| text if SignedUrlClientKey.gate.matches?(text) }
        end

        # A `sig` is Azure's on its own hosts only.
        private def signs?(host : String, text : String, at : Int32) : Bool
          return true if SignedUrlClientKey.azure.matches?(host)
          bytes = text.to_slice
          query = Utf8.text(bytes[at, {bytes.size - at, 4096}.min]).partition(/[\s"'<>]/)[0]
          query.matches?(/(?:#{MARKS})=/)
        end

        # The names that the object at `path` goes by, the shortest first: without the bucket and with it.
        private def keys(host : String, path : String) : Array(String)
          whole = decoded(path.delete('\\')).lchop('/')
          return [whole] unless SignedUrlClientKey.bucket_first.matches?(host)
          inside = whole.partition('/')[2]
          inside.empty? ? [whole] : [inside, whole]
        end

        private def named?(value : String, keys : Array(String)) : Bool
          return false unless (3..LONGEST_KEY).includes?(value.bytesize)
          if value.includes?("://")
            return false if value.includes?('?')
            value = value.partition("://")[2].partition('/')[2]
          end
          value = value.lchop('/')
          value = decoded(value) if value.includes?('%') && !keys.includes?(value)
          keys.includes?(value) && SignedUrlClientKey.named.matches?(value) && !random?(keys.first)
        end

        # A nanoid or a KSUID has small and large letters and digits in no order, about two of a kind in a row.
        private def random?(key : String) : Bool
          return true if SignedUrlClientKey.random.matches?(key)
          key.split(/[\/.]/).any? do |name|
            letters = name.count(&.ascii_alphanumeric?)
            next false unless letters >= 10 && name.matches?(/[A-Z]/) && name.matches?(/[a-z]/) && name.matches?(/\d/)
            letters <= name.scan(SignedUrlClientKey.part).size * (letters < 16 ? 2.0 : letters < 24 ? 2.4 : 3.0)
          end
        end

        private def decoded(text : String) : String
          text.includes?('%') ? URI.decode(text).scrub : text
        end
      end
    end
  end
end
