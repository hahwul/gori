require "./context"

module Gori
  module Probe
    module Passive
      # The findings of the bodies scanned last, for an exchange that comes again.
      #
      # A page loads the scripts the page before it loaded, and with the browser's cache off, as testers
      # have it, a session is mostly the same few bundles: a quarter of the script bytes of ordinary
      # browsing had been scanned before. Reading one takes a thousand times as long as knowing it again.
      #
      # An exchange is the same one when nothing differs that a rule reads. What the key leaves out is
      # `VOLATILE`, and the rules that do read some of that are run each time (`Rule#each_time?`). A rule
      # whose answer hangs on more than the exchange, as the time or the ledger of planted markers,
      # says so (`Context#once!`), and nothing is kept.
      module Repeats
        # A smaller body is scanned quickly.
        MIN_BODY = 4 * 1024
        KEPT     = 512

        # Says when, by which node, for which page or for which browser an answer was given.
        VOLATILE = Set{
          "accept", "age", "ak-grn", "akamai-grn", "akamai-request-bc", "cf-cache-status", "cf-ray", "date", "eagleid", "expires",
          "nel", "priority", "referer", "report-to", "sec-purpose", "served-from", "server-timing", "via", "x-amz-cf-id",
          "x-amz-cf-pop", "x-amz-id-2", "x-azure-ref", "x-cache", "x-cache-hits", "x-cloud-trace-context",
          "x-envoy-upstream-service-time", "x-fb-connection-quality", "x-fb-debug", "x-msedge-ref", "x-served-by", "x-timer",
          "x-vercel-cache", "x-vercel-id",
        }

        private def self.volatile?(name : String) : Bool
          VOLATILE.includes?(name) || name.ends_with?("request-id") || name.ends_with?("requestid") || name.starts_with?("sec-ch-")
        end

        record Key, head : UInt64, body : UInt64, size : Int32

        alias Findings = Array({Int32, Detection}) # by the rule's place in `RULES`

        # What is kept lies in one buffer, a slot for each exchange. As objects of their own, a few hundred
        # findings that live on among the large texts that come and go had the collector run three times as
        # often.
        SLOT = 1024

        @@slots : Bytes?
        @@slot_of = {} of Key => Int32

        # nil for an exchange that is not worth keeping, or cannot be told by its head and body.
        def self.key(ctx : Context, disabled : Set(String)) : Key?
          detail, row = ctx.detail, ctx.row
          body = detail.response_body
          return unless body && body.size >= MIN_BODY && ctx.ws_messages.empty? && detail.request_body.nil?
          return unless row.method == "GET" && (resp = ctx.response) && !ctx.binary_media?
          hasher = Crystal::Hasher.new
          hasher = {row.scheme, row.host, row.port, row.target, row.status, row.state, row.source, row.content_type}.hash(hasher)
          hasher = {detail.http_version, detail.h2_conn_id.nil?, detail.response_body_truncated?, row.rewritten?,
                    row.intercept_edited?, row.intercept_edited_response?, row.sent_by_gori?, ctx.planted.nil?}.hash(hasher)
          hasher = names(ctx.req.headers, hasher, row.target)
          hasher = names(resp.headers, hasher, row.target)
          hasher = disabled.hash(hasher)
          Key.new(hasher.result, body.hash, body.size)
        end

        # What was found then, as if in `ctx`.
        def self.find(key : Key, ctx : Context) : Findings?
          return unless slot = @@slot_of.delete(key)
          @@slot_of[key] = slot
          io = IO::Memory.new(slice(slot), false)
          Findings.new((io.read_byte || 0_u8).to_i) do
            rule, severity = io.read_byte || 0_u8, io.read_byte || 0_u8
            code, category, title, evidence, host, url = get(io) || "", get(io) || "", get(io) || "", get(io), get(io), get(io)
            {rule.to_i, Detection.new(code, category, host || ctx.host, url || ctx.url, title,
              Store::Severity.new(severity.to_i), evidence, ctx.fid)}
          end
        end

        # An exchange with more findings than a slot holds is not kept.
        def self.keep(key : Key, found : Findings, ctx : Context) : Nil
          return if @@slot_of.has_key?(key) || found.size > UInt8::MAX || 1 + found.sum { |(_, d)| 2 + texts(d, ctx).sum { |text| 2 + (text || "").bytesize } } > SLOT
          slot = @@slot_of.size < KEPT ? @@slot_of.size : @@slot_of.shift[1]
          @@slot_of[key] = slot
          io = IO::Memory.new(slice(slot))
          io.write_byte(found.size.to_u8)
          found.each do |(rule, d)|
            io.write_byte(rule.to_u8)
            io.write_byte(d.severity.value.to_u8)
            texts(d, ctx).each { |text| put(io, text) }
          end
        end

        private def self.texts(d : Detection, ctx : Context) : {String, String, String, String?, String?, String?}
          {d.code, d.category, d.title, d.evidence, (d.host unless d.host == ctx.host), (d.url unless d.url == ctx.url)}
        end

        private def self.slice(slot : Int32) : Bytes
          (@@slots ||= Bytes.new(KEPT * SLOT))[slot * SLOT, SLOT]
        end

        private def self.put(io : IO, text : String?) : Nil
          io.write_bytes(text ? text.bytesize.to_u16 : UInt16::MAX)
          io << text
        end

        private def self.get(io : IO) : String?
          size = io.read_bytes(UInt16)
          io.read_string(size) unless size == UInt16::MAX
        end

        private def self.names(headers : Proxy::Codec::HeaderList, hasher : Crystal::Hasher, target : String) : Crystal::Hasher
          headers.each do |h|
            name = h.name.downcase
            if name == "cookie"
              hasher = cookies(h.value.to_slice, hasher, target.to_slice)
            elsif !volatile?(name) || object.matches?(Utf8.subject(h.value))
              hasher = h.value.hash(name.hash(hasher))
            elsif name == "referer" && asked?(headers)
              hasher = origin(h.value).hash(hasher)
            end
          end
          hasher
        end

        # How a token or a serialized object opens, wherever it stands.
        class_getter object : Regex { Utf8.tolerant(/eyJ|\.eJ|rO0|Tzo|YTo|BAh|gA[JNSW]|AAEAAAD|\/wE|%2FwE|aced0005|(?:[Oa]|%4F|%61)(?::|%3A)\d/i) }

        # All but those of analytics scripts and of the edge, which change from page to page and which no rule
        # counts, unless one holds an object or what the URL holds too.
        private def self.cookies(line : Bytes, hasher : Crystal::Hasher, target : Bytes) : Crystal::Hasher
          while line.size > 0
            crumb = line[0, line.index(';'.ord.to_u8) || line.size]
            line = line[{crumb.size + 1, line.size}.min..]
            eq = crumb.index('='.ord.to_u8) || crumb.size
            hasher = crumb.hash(hasher) if !CacheableApi.tracking?(AsciiBytes.trim(crumb[0, eq])) || object.matches?(Utf8.text(crumb)) ||
                                           holds_param?(crumb, target)
          end
          hasher
        end

        # What `Context#cookie_holds?` asks of a parameter's value.
        private def self.holds_param?(crumb : Bytes, target : Bytes) : Bool
          at = target.index('?'.ord.to_u8) || return false
          while at
            stop = target.index('&'.ord.to_u8, at + 1) || target.size
            pair = target[at + 1, stop - at - 1]
            value = pair[(pair.index('='.ord.to_u8) || pair.size - 1) + 1..]
            return true if value.size >= 8 && AsciiBytes.index(crumb, value)
            at = stop < target.size ? stop : nil
          end
          false
        end

        # `Cors` and `VulnerableJsLibrary` ask the Referer whose page made the request, the one beside an `Origin`,
        # the other when the browser does not say it itself.
        private def self.asked?(headers : Proxy::Codec::HeaderList) : Bool
          headers.has?("Origin") || !headers.has?("Sec-Fetch-Site")
        end

        private def self.origin(referer : String) : String
          from = referer.byte_index("://") || return referer
          referer.byte_index('/', from + 3).try { |stop| referer.byte_slice(0, stop + 1) } || referer
        end
      end
    end
  end
end
