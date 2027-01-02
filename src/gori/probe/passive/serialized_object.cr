require "uri"
require "base64"
require "compress/gzip"
require "./rule"
require "../../decoder/serialized"
require "../../media_type"
require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # Native-serialization blobs carried in client-controllable data (category "infoleak").
      # A Java/.NET/PHP/Python/Ruby object graph round-tripping through a cookie, a parameter, or an ASP.NET
      # ViewState field is the classic insecure-deserialization surface: if the server hands the
      # blob back to a native deserializer without integrity protection, a crafted object graph
      # is remote code execution (ysoserial, ViewState gadgets, PHP POP chains). Passive
      # analysis cannot prove the sink deserializes it — that is what the manual loop is for —
      # but it can point the operator straight at the surface.
      #
      # PRECISION over recall, like the sibling `exposed_config`. Every signature is a serialized
      # stream's MAGIC PREFIX matched in a VALUE POSITION (a cookie value, a query/body parameter
      # value, a hidden-field value), never a keyword scanned across a whole body. The magics are
      # so distinctive — `rO0AB` is base64 for Java's `AC ED 00 05` stream header, `AAEAAAD/////`
      # is base64 for the .NET BinaryFormatter record header — that a value-position prefix match
      # is effectively zero-FP. `/wE` (base64 `FF 01`) is shorter, so it is only ever read as a
      # serialized surface when it sits in a value position AND is followed by a base64 run, and
      # an ENCRYPTED ViewState (opaque base64 that does not begin `/wE`) is deliberately NOT
      # flagged — encryption is the fix, so flagging it would punish the secure configuration.
      class SerializedObject < Rule
        def info : RuleInfo
          RuleInfo.new("serialized_object", "Serialized object exposure",
            "Detects native-serialization blobs (Java, .NET BinaryFormatter/ViewState, PHP, Python pickle, " \
            "Ruby Marshal) in cookies, parameters, request bodies, and hidden fields — the insecure-deserialization attack surface — " \
            "and an ASP.NET ViewState that parses whole with no MAC after it.",
            Category::INFOLEAK)
        end

        # base64( AC ED 00 05 ) — the Java serialization stream magic + version. Every Java
        # `ObjectOutputStream` byte stream, and every ysoserial payload, begins with it.
        JAVA_B64 = "rO0AB"
        # The same stream hex-encoded (some frameworks hex a serialized cookie); anchored at the
        # start so a hex blob merely CONTAINING these bytes later does not match.
        class_getter java_hex : Regex { /\Aaced0005/i }
        # base64( 00 01 00 00 00 FF FF FF FF ) — the .NET BinaryFormatter SerializationHeaderRecord.
        NET_BINFMT = "AAEAAAD/////"
        # An ASP.NET / JSF LosFormatter ViewState value: base64( FF 01 … ) → `/wE…`. The trailing
        # base64 run keeps a literal value of `/wE` (or a path like `/web`) from matching.
        class_getter viewstate : Regex { /\A\/wE[A-Za-z0-9+\/]{8,}={0,2}/ }
        # A PHP `serialize()`d object: `O:<len>:"ClassName":<count>:{`. The full structural shape
        # (class-name length, quoted name, property count, brace) is what a prose `O:` cannot fake.
        class_getter php_object : Regex { /\AO:\d{1,5}:"[^"]{1,256}":\d{1,6}:\{/ }
        # A `serialize()`d ARRAY, the shape a PHP cart, preference or "remember me" cookie usually
        # carries. It is the same `unserialize()` call on input the client controls, so an `O:`
        # element swapped in reaches the same POP chain. The header must be followed by `}` or a
        # typed first key (`i:N;` / `s:N:"`), which an ordinary `a:` value does not produce.
        class_getter php_array : Regex { /\Aa:\d{1,6}:\{(?:\}|i:-?\d{1,20};|s:\d{1,6}:")/ }
        # base64( 04 08 ) and a hash, an object or an array — Ruby's `Marshal.dump`, which Rack and
        # Sinatra keep a session in. `--<hex>` behind it is the signature of a cookie the server checks.
        class_getter ruby_marshal : Regex { /\ABAh[7bJv][A-Za-z0-9+\/%=\-_]{8,}/ }
        class_getter ruby_signature : Regex { /--[0-9a-f]{40,128}\z/ }
        # base64( 80 <protocol 2..5> ), the head of a Python pickle; its last byte is `.` (STOP).
        class_getter pickle : Regex { /\Ag(?:AJ|AN|AS|AW)[A-Za-z0-9+\/_\-]{8,}={0,2}\z/ }
        # How any of them opens as a member of JSON, and the Java stream as a body of its own.
        class_getter json_member : Regex { Utf8.tolerant(/"([^"\\]{1,64})"\s*+:\s*+"((?:rO0AB|[Aa][Cc][Ee][Dd]0005|AAEAAAD\\?\/|[Oa]:\d|Tzo|YTo|BAh|gA[JNSW])(?:[^"\\]++|\\.)*+)(?:"|\\?\z)/) }
        MAX_MEMBERS = 64
        JAVA_STREAM = Bytes[0xac, 0xed, 0x00, 0x05]

        # An `<input …>` that both names itself a ViewState field AND carries a value, capturing
        # the value. Two orderings (name-before-value and value-before-name) are both covered
        # because the leading `[^<>]*` scans the whole tag up to whichever attribute it needs. It
        # stops at `<` so that a body of unclosed `<input` tags does not have each read to the end.
        # Group 1 is the field NAME (captured inside the lookahead), group 2 the value. The name
        # is captured rather than re-derived from the body, because "which framework is this?"
        # has to be answered by the tag that matched: a page can mention `javax.faces.ViewState`
        # in a script or a second form while the input that actually carries the blob is
        # `__VIEWSTATE`, and a whole-body test then labels the ASP.NET finding as JSF.
        class_getter viewstate_input : Regex do
          Utf8.tolerant(/<input\b(?=[^<>]*\bname\s*=\s*["'](__VIEWSTATE|(?:javax|jakarta)\.faces\.ViewState)["'])[^<>]*\bvalue\s*=\s*["']([^"']*)["']/i)
        end

        # Cheap gate in front of VIEWSTATE_INPUT, whose `<input\b(?=…` opening gives PCRE no
        # literal to skip on. It is a REGEX, not the pair of `String#includes?("VIEWSTATE")` /
        # `includes?("ViewState")` calls it replaces: `String#includes?` is a naive byte search,
        # so those two cost ~170µs on a 64 KiB body while this costs a fraction of that — and
        # this rule is not response-shape-gated, so EVERY response with a body paid them. Same
        # trap, same fix, as the `includes?` prefilters in `debug_mode_exposed` and `sourcemap`.
        #
        # It spells out the two FIELD NAMES rather than a bare `/viewstate/i`. The short form is
        # tempting (it is /i, so it also picks up a lowercase `__viewstate` the old exact-case
        # pair missed) but it matches the plain identifier `viewState` — the standard prop name
        # in react-map-gl / deck.gl and a common local in map and canvas SPAs — and every such
        # page would then pay a whole-body `scan(VIEWSTATE_INPUT)`, whose `[^>]*`+`\bvalue`
        # backtracks per `<input` tag. Naming the fields keeps the /i widening (the lowercase
        # field is still caught) without opening the gate onto ordinary SPA bundles.
        #
        # Opening on the literal the names share, with the rest looked back for: the two-name
        # alternation cost 7.8µs over an 18 KB page, this 0.7µs.
        class_getter viewstate_marker : Regex { Utf8.tolerant(/ViewState(?<=__VIEWSTATE|javax\.faces\.ViewState|jakarta\.faces\.ViewState)/i) }

        MAX_VIEWSTATE_B64 = 21_848 # 16 KiB decoded, in base64 characters

        def check(ctx : Context, acc : Array(Detection)) : Nil
          # evidence => severity, deduped within the flow (a cookie echoed in both the request
          # and the response would otherwise report twice); keep the higher severity per label.
          hits = {} of String => Store::Severity

          scan_request(ctx, hits)
          scan_response(ctx, hits, acc)

          hits.each do |evidence, sev|
            acc << Detection.new("serialized_object", Category::INFOLEAK, ctx.host, ctx.url,
              "Serialized object exposed", sev, evidence, ctx.fid)
          end
        end

        # Request side is CLIENT-CONTROLLABLE — the operator supplied the bytes, so if a sink
        # deserializes them this is the exploitable direction. Scored Medium.
        private def scan_request(ctx : Context, hits : Hash(String, Store::Severity)) : Nil
          # Every Cookie line, not the last: an h2 client splits the jar into one field per crumb
          # (RFC 9113 §8.2.3), and the capture keeps each as its own line.
          ctx.req.headers.each do |h|
            next unless h.name.compare("Cookie", case_insensitive: true) == 0
            each_pair(h.value, ';') do |name, value|
              if fmt = classify(value)
                mark(hits, fmt, "cookie '#{name}'", signed?(value) ? Store::Severity::Low : Store::Severity::Medium)
              end
            end
          end

          ctx.query_pairs.each do |(name, value)|
            if fmt = classify(value)
              mark(hits, fmt, "parameter '#{display(name)}'", request_severity(name, value))
            end
          end

          if urlencoded_request?(ctx) && (body = ctx.request_body_text)
            zipped = nil.as(String?)
            each_pair(body, '&') do |name, value|
              # Only the first is opened, however many there are.
              if zipped.nil? && JSF_FIELDS.includes?(name)
                zipped = value
                mark(hits, "Java serialized object", "parameter '#{name}'", Store::Severity::Medium) if zipped_java?(percent_decode(value))
              end
              if fmt = classify(value)
                mark(hits, fmt, "parameter '#{display(name)}'", request_severity(name, value))
              end
            end
          end
          scan_body(ctx, hits)
        end

        # A Java stream that is the whole body (Spring's HttpInvoker, JBoss' JMXInvokerServlet), or a
        # member of a JSON one.
        private def scan_body(ctx : Context, hits : Hash(String, Store::Severity)) : Nil
          if ctx.detail.request_body.try { |body| body.size > 4 && body[0, 4] == JAVA_STREAM }
            return mark(hits, "Java serialized object", "the request body", Store::Severity::Medium)
          end
          ctx.multipart_fields.each do |(name, value)|
            classify(value).try { |fmt| mark(hits, fmt, "parameter '#{evidence_text(name)}'", request_severity(name, value)) }
          end
          return unless Gori::MediaType.json_document?(ctx.req.headers.get?("Content-Type")) && (body = ctx.request_body_text)
          read = 0
          body.scan(SerializedObject.json_member) do |m|
            value = m[2].includes?('\\') ? m[2].gsub(/\\(["\\\/])/, "\\1") : m[2]
            next unless fmt = classify(value)
            mark(hits, fmt, "JSON member '#{evidence_text(m[1])}'", signed?(value) ? Store::Severity::Low : Store::Severity::Medium)
            break if (read += 1) > MAX_MEMBERS
          end
        end

        # A Rack session, or what Zendesk's pages report back, behind its signature: the server checks that before
        # it reads the object.
        private def signed?(value : String) : Bool
          value.includes?("--") && SerializedObject.ruby_signature.matches?(Utf8.subject(value))
        end

        # A postback of an ASP.NET page carries its state back signed, unless MAC was switched off:
        # without the machine key nobody but the server can change it, so it is worth what the
        # hidden field it came from is. A state the parser cannot judge keeps the request's tier.
        SIGNED_FIELDS = {"__VIEWSTATE", "__EVENTVALIDATION"}

        private def request_severity(name : String, value : String) : Store::Severity
          return Store::Severity::Low if signed?(value)
          return Store::Severity::Medium unless SIGNED_FIELDS.includes?(name)
          value = percent_decode(value).strip
          return Store::Severity::Medium if value.bytesize > MAX_VIEWSTATE_B64
          mac = Decoder::Serialized::DotnetViewState.mac(Base64.decode(value))
          mac.present? ? Store::Severity::Low : Store::Severity::Medium
        rescue Base64::Error
          Store::Severity::Medium
        end

        # Response side is a SURFACE INDICATOR: the server emits the blob (a Set-Cookie, an
        # unencrypted ViewState hidden field) and the client posts it back, so it points at a
        # deserializer without proving the operator can drive it yet. Scored Low.
        private def scan_response(ctx : Context, hits : Hash(String, Store::Severity), acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          resp.headers.get_all("Set-Cookie").each do |raw|
            nv = raw.split(';', 2)[0]
            eq = nv.index('=') || next
            name = nv[0...eq].strip
            if fmt = classify(nv[(eq + 1)..].strip)
              mark(hits, fmt, "Set-Cookie '#{name}'", Store::Severity::Low)
            end
          end

          if (body = ctx.body_text) && ctx.sieve.may?(SerializedObject.viewstate_marker) && SerializedObject.viewstate_marker.matches?(body)
            scan_fields(ctx, body, hits, acc)
          end
        end

        private def scan_fields(ctx : Context, body : String, hits : Hash(String, Store::Severity), acc : Array(Detection)) : Nil
          zipped = parsed = false
          body.scan(SerializedObject.viewstate_input) do |m|
            label = field_label(m[1])
            if !zipped && m[2].starts_with?(JAVA_GZIP)
              zipped = true
              mark(hits, "Java serialized object", "#{label} field", Store::Severity::Low) if zipped_java?(m[2])
            end
            next unless fmt = classify(m[2])
            mark(hits, fmt, "#{label} field", Store::Severity::Low)
            next if parsed || label != "__VIEWSTATE"
            parsed = true
            next unless mac_absent?(body, m[2])
            acc << Detection.new("viewstate_mac_disabled", Category::INFOLEAK, ctx.host, ctx.url,
              "ASP.NET ViewState without a MAC", Store::Severity::High, "__VIEWSTATE field", ctx.fid)
          end
        end

        # `EnableViewStateMac` off, proved by the LosFormatter parser: the value decodes, parses
        # to its last byte, and nothing trails it (`DotnetViewState.mac`). Undecidable refuses.
        #
        # A page that splits its state over `__VIEWSTATEFIELDCOUNT` inputs is refused outright: a
        # chunk boundary can fall right after the value tree, leaving the MAC in the next field,
        # and the first chunk then reads as MAC-less.
        #
        # The parser renders JSON as it walks, about 9 µs per decoded KiB on a real page and 23 µs
        # on a hostile run of one-byte nulls, so a value over MAX_VIEWSTATE_B64 characters (about
        # 16 KiB decoded) is not read. Known miss: a larger MAC-less state, and one cut by the
        # capture's own body limit. Only the first `__VIEWSTATE` input of a page is parsed, whatever
        # its verdict: a page repeating the field would otherwise pay the parse once per copy.
        private def mac_absent?(body : String, value : String) : Bool
          value = value.strip
          return false if value.bytesize > MAX_VIEWSTATE_B64
          data = Base64.decode(value)
          # After the parse, not before it: a naive byte search over the body is the cost the
          # marker regex above exists to avoid, so only the rare MAC-less hit pays it.
          Decoder::Serialized::DotnetViewState.mac(data).absent? && !body.includes?("__VIEWSTATEFIELDCOUNT")
        rescue Base64::Error
          false
        end

        # Normalise the captured field name to its canonical spelling, so a lowercase
        # `__viewstate` (which the /i pattern accepts) still reports as `__VIEWSTATE` and the
        # evidence string stays stable across flows — evidence for this code ACCUMULATES per
        # (code, host), so a casing variant would otherwise split into a second entry.
        private def field_label(name : String) : String
          JSF_FIELDS.find { |jsf| name.compare(jsf, case_insensitive: true) == 0 } || "__VIEWSTATE"
        end

        # Classify one VALUE by its serialized magic, trying the raw form and — for the query /
        # body params that arrive percent-encoded — a decoded form. nil when nothing matches.
        # A quoted cookie counts too. A header value is captured bytes and may be invalid UTF-8, which PCRE RAISES on (the
        # whole rule's findings for the flow are then lost); every magic is ASCII, so scrubbing
        # cannot hide a match.
        private def classify(raw : String) : String?
          return unless opens_a_stream?(raw)
          raw = Utf8.subject(raw)
          # Percent-encoding hides the punctuation, so only a value that has some reads differently.
          format(raw) || (format(percent_decode(raw)) if raw.includes?('%'))
        end

        # The first byte of a value says whether any magic below can open it. Every request pays for
        # each of its parameters and cookies, and a page's own analytics call has sixty.
        private def opens_a_stream?(value : String) : Bool
          bytes = value.to_slice
          at = bytes.index { |b| !(b.unsafe_chr.ascii_whitespace? || b === '"') } || return false
          bytes[at].unsafe_chr.in?('r', 'A', 'a', '/', 'O', 'T', 'Y', 'B', 'g', '%')
        end

        private def format(value : String) : String?
          # Tomcat and Python's `http.cookies` put quotes around a value with a `=` or a `/` in it.
          v = value.lstrip.lchop('"').lstrip
          case v[0]?
          when 'r', 'A', 'a' then java_net_or_php_array(v)
          when 'O', 'T', 'Y' then php_object(v)
          when '/'           then "ASP.NET ViewState (unencrypted)" if SerializedObject.viewstate.matches?(v)
          when 'B'           then "Ruby Marshal object" if SerializedObject.ruby_marshal.matches?(v)
          when 'g'           then "Python pickle" if pickle?(v)
          end
        end

        JSF_FIELDS = {"javax.faces.ViewState", "jakarta.faces.ViewState"}

        # base64( 1F 8B 08 00 00 00 00 00 00 ), a gzip that bears no time: how Java writes one. Mojarra, the JSF of
        # most servers, keeps the state of a page in it.
        JAVA_GZIP   = "H4sIAAAAAAAA"
        GZIP_PREFIX = 400 # characters, enough for the first bytes to come out

        private def zipped_java?(v : String) : Bool
          return false unless v.starts_with?(JAVA_GZIP)
          head = v.byte_slice(0, {v.bytesize, GZIP_PREFIX}.min // 4 * 4)
          opened = Bytes.new(JAVA_STREAM.size)
          Compress::Gzip::Reader.open(IO::Memory.new(Base64.decode(head)), &.read_fully?(opened)) != nil && opened == JAVA_STREAM
        rescue Base64::Error | IO::Error | Compress::Gzip::Error | Compress::Deflate::Error
          false
        end

        private def php_object(v : String) : String?
          return php_in_base64(v) if v.starts_with?("Tzo") || v.starts_with?("YTo")
          "PHP serialized object" if SerializedObject.php_object.matches?(v)
        end

        private def java_net_or_php_array(v : String) : String?
          return "Java serialized object" if v.starts_with?(JAVA_B64)
          return ".NET BinaryFormatter object" if v.starts_with?(NET_BINFMT)
          return "PHP serialized array" if SerializedObject.php_array.matches?(v)
          "Java serialized object" if SerializedObject.java_hex.matches?(v)
        end

        private def pickle?(v : String) : Bool
          v = v.rchop('"')
          return false unless SerializedObject.pickle.matches?(v)
          bytes = Base64.decode(v)
          bytes[0] == 0x80 && bytes[-1] === '.'
        rescue Base64::Error | IndexError
          false
        end

        # The same PHP headers behind base64 (`O:` is `Tzo`, `a:` is `YTo`), how a framework that
        # keeps a serialized value in a cookie usually writes it. Only the head is decoded.
        private def php_in_base64(value : String) : String?
          head = value.byte_slice(0, {value.bytesize, 400}.min).tr("-_", "+/")
          run = head.to_slice.index { |b| !(b.chr.ascii_alphanumeric? || b === '+' || b === '/') } || head.bytesize
          text = Base64.decode_string(head.byte_slice(0, run // 4 * 4)).scrub
          return "PHP serialized object" if SerializedObject.php_object.matches?(text)
          "PHP serialized array" if SerializedObject.php_array.matches?(text)
        rescue Base64::Error
          nil
        end

        private def mark(hits : Hash(String, Store::Severity), fmt : String,
                         location : String, sev : Store::Severity) : Nil
          evidence = "#{fmt} in #{location}"
          cur = hits[evidence]?
          hits[evidence] = sev if cur.nil? || sev > cur
        end

        # Split a `name=value; name=value` (cookies) or `name=value&…` (form) list, yielding each
        # trimmed pair. Valueless segments are skipped — a serialized blob is always a value.
        private def each_pair(raw : String, sep : Char, & : String, String ->) : Nil
          raw.split(sep) do |pair|
            eq = pair.index('=') || next
            name = pair[0...eq].strip
            next if name.empty?
            yield name, pair[(eq + 1)..].strip
          end
        end

        private def urlencoded_request?(ctx : Context) : Bool
          ct = ctx.req.headers.get?("Content-Type")
          !ct.nil? && ct.downcase.includes?("application/x-www-form-urlencoded")
        end

        # scrub: percent-decoding can RE-introduce invalid UTF-8 (`%80`), which PCRE refuses;
        # a real serialized magic is ASCII, so scrubbing cannot hide a match. `URI.decode` (not
        # decode_www_form) so a base64 `+` is not turned into a space.
        private def percent_decode(s : String) : String
          URI.decode(s).scrub
        rescue
          s
        end

        private def display(name : String) : String
          percent_decode(name)
        end
      end
    end
  end
end
