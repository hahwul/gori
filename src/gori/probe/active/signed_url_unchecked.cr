require "digest/crc32"
require "./types"
require "./evidence"
require "./insertion_points"
require "./differential"
require "./route"
require "../../sign_in"
require "../../media_type"
require "../../static_asset"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # A signed link (`/download?file=invoice-7.pdf&expires=…&sig=…`) opens one file for whoever has it, for
      # as long as it says. When the server hands the file out whatever the signature is, the name and the
      # expiry can be changed as well: every file of every user, for good.
      #
      # The first request is the captured one with every character of the signature changed, its length and
      # alphabet kept. A server that checks refuses it, and that is one request. Where the captured kind of
      # answer comes back, three more explain it: the captured request again, which must get the same content
      # as that and as the capture (a link that expired since gets one notice for either signature); the path
      # without its query, since a page that ignores all of its parameters (the shell of a single-page app,
      # which has the signature checked by a later call) is no signed file; and, for a request with
      # credentials, the changed one without them.
      #
      # Medium when a file is served that way to anyone. Low when a session is needed as well, when a cache
      # answered, which may never have asked the server, and for a page or an API answer, whose signature may
      # guard what comes after it.
      #
      # Asked once per directory and file type: a page of attachments has one check behind all of them.
      class SignedUrlUnchecked < Rule
        # By name, lower case without `-` and `_`. The second ones also name other things, so they count only
        # beside an expiry, and the first of them whose value is one.
        SIGNATURES  = {"sig", "signature", "sign", "hmac", "xsignature", "urlsignature", "xamzsignature", "xgoogsignature", "wssecret", "txsecret"}
        WITH_EXPIRY = {"token", "auth", "st", "hm", "md5", "verify", "digest", "checksum", "hash", "key"}
        EXPIRIES    = Set{"expires", "expire", "expiry", "expiration", "expiresat", "xamzexpires", "xgoogexpires", "validuntil",
                          "deadline", "ttl", "wstime", "txtime"}
        # Also an experiment or the id of a mail, unless the value is a time.
        SHORT_EXPIRIES = Set{"e", "ex", "exp", "se"}
        # What CDNs put the expiry and the signature into together: `auth_key=1893456000-0-0-<md5>`,
        # `verify=1893456000-<base64>`, `hdnts=exp=1893456000~acl=/*~hmac=<hex>`.
        STAMPED = {"authkey", "verify", "hdnts", "hdnea"}

        # 16 or more characters of hex or base64.
        VALUE  = /\A(?=[^0-9]*[0-9])(?=[^A-Za-z]*[A-Za-z])[A-Za-z0-9+\/_~=-]{16,}\z/
        TIME   = /\d{9,13}|[6-9][0-9a-f]{7}|\d{4}-?\d\d-?\d\d[T0-9:.%Z+-]*/i
        EXPIRY = /\A(?:\d{3,}|#{TIME})\z/
        STAMP  = /\A(?:[a-z]+=)?\d{10}[-~]\S*[0-9a-z+\/%=]{16}\z/i
        # What of such a value is not the signature.
        STAMP_HEAD = /\A(?:.*~[a-z]+=|\d{10}-(?:\w{1,40}-\d+-)?)/i

        # Counting pixels and `{"ok":true}` answer everything alike.
        MIN_BODY = 200

        # A capture that asked for what changed since. A part of a video is asked for as a part again.
        DROP = Set{"if-none-match", "if-modified-since", "if-range"}

        CHANGED   = 0
        ORIGINAL  = 1
        BARE      = 2
        ANONYMOUS = 3

        def info : RuleInfo
          RuleInfo.new("signed_url_unchecked", "Signed URL not verified",
            "Re-requests a URL that carries a signature (sig, signature, hmac, or a token beside an expiry) with the " \
            "signature changed; flags the same content coming back.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..4
        end

        # The location of the param where an expiry stands beside it.
        EXPIRING = "expiring"

        private record Signed, path : String, slot : InsertionPoints::Slot, expiry : Bool

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail).try { |signed| key_string(detail, signed) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          signed = gate(detail) || return nil
          change = InsertionPoints::Change.new(replace: tampered(signed.slot.value))
          changed = without_conditions(InsertionPoints.build(detail, [{signed.slot, change}]))
          original = without_conditions(InsertionPoints.build(detail, InsertionPoints::NO_CHANGES))
          target = Proxy::Codec::Http1.parse_request_line(changed)[1]
          Plan.new(changed, [Param.new(signed.expiry ? EXPIRING : "query", signed.slot.name, "")], key_string(detail, signed),
            [original, rebuild_target(original, nil, signed.path), anonymous(detail, target)])
        end

        private def anonymous(detail : Store::FlowDetail, target : String) : Bytes
          headers = Proxy::Codec::Http1.parse_request_head(detail.request_head).headers
          kept = {"Range", "Referer"}.compact_map { |name| headers.get?(name).try { |value| "#{name}: #{value}" } }
          request = anonymous_get(detail.request_head, target)
          kept.empty? ? request : rebuild(request, nil, &.concat(kept))
        end

        private def without_conditions(request : Bytes) : Bytes
          rebuild(request, nil) { |lines| drop_headers!(lines, DROP) }
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          case results.size - 1
          when CHANGED  then !served?(results[CHANGED])
          when ORIGINAL then !same?(results[CHANGED], results[ORIGINAL])
          when BARE     then ignores_query?(plan, results)
          else               true
          end
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          case results.size
          when BARE      then !still_captured?(results[ORIGINAL], detail)
          when ANONYMOUS then !credentials?(detail) || Evidence.unsent?(results[BARE])
          else                false
          end
        end

        # Whether the captured URL still gets what it got.
        private def still_captured?(original : Repeater::Result, detail : Store::FlowDetail) : Bool
          return false unless served?(original) && as_captured?(original, detail)
          return true if original.body == detail.response_body
          captured = decoded_body(detail.response_head, detail.response_body) || Bytes.empty
          Differential.page(probe_status(original), Differential.steady(captured)).same?(page(original))
        end

        private def page(result : Repeater::Result) : Differential::Page
          page_of(result, [] of String) { |body| Differential.steady(body) }
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless results.size > ANONYMOUS && as_captured?(results[CHANGED], detail)
          return [] of Detection if Evidence.unsent?(results[BARE]) || ignores_query?(plan, results)
          return [] of Detection unless same?(results[CHANGED], results[ORIGINAL]) && still_captured?(results[ORIGINAL], detail)
          anyone = !credentials?(detail) || same?(results[ANONYMOUS], results[CHANGED])
          # An API that wants the session and nothing of its query is as safe as the ones that have none.
          return [] of Detection if !anyone && !file?(results[CHANGED]) && same?(results[BARE], results[ORIGINAL])
          [finding(detail, plan.params[0].name.scrub, results[CHANGED], anyone, same?(results[BARE], results[ORIGINAL]))]
        rescue
          [] of Detection
        end

        # `bare`: it may be left out as well. Then nothing but its name says that a `token` or a `key` is a
        # signature, and the file may be public.
        private def finding(detail : Store::FlowDetail, name : String, changed : Repeater::Result, anyone : Bool, bare : Bool) : Detection
          cached = cached?(changed)
          sure = !bare || SIGNATURES.includes?(plain(name)) || STAMPED.includes?(plain(name))
          Detection.new("signed_url_unchecked", Category::ACTIVE, detail.row.host, detail.row.url,
            "Signature of a signed URL not verified", sure && anyone && !cached && file?(changed) ? Store::Severity::Medium : Store::Severity::Low,
            "#{name} #{bare ? "changed or left out" : "changed"}, same content" \
            "#{", from a cache" if cached}#{"; the session is needed too" unless anyone}"[0, 120], detail.row.id, leg: CHANGED)
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        private def served?(result : Repeater::Result) : Bool
          Evidence.complete?(result) && probe_status(result).in?(200, 206)
        end

        private def cached?(result : Repeater::Result) : Bool
          headers = Proxy::Codec::Http1.parse_response_head(result.head).headers
          return true if headers.get?("Age").try(&.to_i?).try(&.>(0))
          headers.any? do |header|
            name, value = header.name.scrub.downcase, header.value.scrub
            case name
            when "x-varnish"            then value.matches?(/\d\s+\d/)
            when "x-cache-hits"         then value.matches?(/[1-9]/)
            when "server-timing"        then value.matches?(/cache[^,]{0,40}\b(?:hit|stale|revalidated?)\b/i)
            when .ends_with?("control") then false
            else                             name.includes?("cache") && value.matches?(/(?<![a-z])(?:hit|stale|updating|revalidated)(?![a-z])/i)
            end
          end
        end

        # An error that comes with a 200 is seldom a PDF.
        private def as_captured?(result : Repeater::Result, detail : Store::FlowDetail) : Bool
          Gori::MediaType.essence(response_content_type(result)) == Gori::MediaType.essence(detail.row.content_type)
        end

        # The same bytes, or one page that words a token or a time anew.
        private def same?(a : Repeater::Result, b : Repeater::Result) : Bool
          return false unless served?(a) && served?(b)
          a.body == b.body || page(a).same_shape?(page(b))
        end

        # Whether the path alone gets the same. For a file with an expiry that is the finding itself: the
        # signature is not even asked for. So it is for the JSON of a record in the path, where the name says that
        # it is a signature. A page may print its query, so for one it is enough to be near.
        private def ignores_query?(plan : Plan, results : Array(Repeater::Result)) : Bool
          bare, original = results[BARE], results[ORIGINAL]
          expiring = plan.params[0].location == EXPIRING
          signed = file?(original) || (expiring && Gori::MediaType.json?(response_content_type(original)) &&
                                       SIGNATURES.includes?(plain(plan.params[0].name)) && record?(path_of(plan.request)))
          return served?(bare) && page(bare).same?(page(original)) unless signed
          same?(bare, original) && !expiring
        end

        # Whether the path says which record it is (`/invoices/7.json`), and not `/download` alone.
        private def record?(path : String) : Bool
          path.scrub.partition('?')[0].split('/').any? { |segment| segment.each_char.any?(&.ascii_number?) && !VERSION.matches?(segment) }
        end

        private VERSION = /\Av\d{1,2}(?:\.\d+)?\z/i

        private def file?(result : Repeater::Result) : Bool
          type = response_content_type(result)
          !Gori::MediaType.html_document?(type) && !Gori::MediaType.json?(type)
        end

        # Whether the request says who sent it: by a cookie, or by any header that a browser does not send by
        # itself.
        private def credentials?(detail : Store::FlowDetail) : Bool
          Proxy::Codec::Http1.parse_request_head(detail.request_head).headers.any? do |header|
            name = header.name.scrub.downcase
            !(ORDINARY.includes?(name) || name.starts_with?("sec-") || name.starts_with?("accept") || name.starts_with?("if-"))
          end
        end

        ORDINARY = Set{"host", "user-agent", "connection", "keep-alive", "proxy-connection", "referer", "origin", "upgrade-insecure-requests",
                       "cache-control", "pragma", "priority", "te", "dnt", "range", "content-type", "content-length", "x-requested-with", "via", "save-data", "dpr", "width",
                       "viewport-width", "device-memory", "downlink", "ect", "rtt"}

        private def gate(detail : Store::FlowDetail) : Signed?
          return nil unless readable?(detail) && !Proxy::Codec::Http1.obfuscated_header?(detail.request_head)
          surface = InsertionPoints.enumerate(detail, Options::DEFAULT, QUERY) || return nil
          named = surface.slots.map { |slot| {plain(slot.name), slot} }
          slot, expiry = signed(named) || return nil
          Signed.new(surface.path, slot, expiry) if meant_for_one?(detail, expiry) && !over?(named, detail)
        end

        # The parameter that holds the signature, and whether an expiry stands beside it.
        private def signed(named : Array({String, InsertionPoints::Slot})) : {InsertionPoints::Slot, Bool}?
          named.each do |(name, slot)|
            return {slot, true} if STAMPED.includes?(name) && slot.value.valid_encoding? && STAMP.matches?(slot.value)
          end
          expiry = named.any? { |(name, slot)| expiry?(name, slot.value.scrub) }
          slot = signature(named, SIGNATURES) || (signature(named, WITH_EXPIRY) if expiry)
          slot ? {slot, expiry} : nil
        end

        # Whether the link had expired when it was captured, and what came may be the notice. A file is none, and
        # `wsTime` is when the link was signed.
        private def over?(named : Array({String, InsertionPoints::Slot}), detail : Store::FlowDetail) : Bool
          return false unless page?(detail)
          named.any? do |(name, slot)|
            next false if name == "wstime"
            next false unless (EXPIRIES.includes?(name) || SHORT_EXPIRIES.includes?(name)) && slot.value.size.in?(10, 13)
            seconds = slot.value.to_i64? || next false
            seconds //= 1000 if slot.value.size == 13
            seconds < detail.row.created_at // 1_000_000
          end
        end

        # The first of `names` that holds a signature.
        private def signature(named : Array({String, InsertionPoints::Slot}), names : Enumerable(String)) : InsertionPoints::Slot?
          names.each do |wanted|
            named.each { |(name, slot)| return slot if name == wanted && signature?(slot.value) }
          end
          nil
        end

        private def expiry?(name : String, value : String) : Bool
          return EXPIRY.matches?(value) if EXPIRIES.includes?(name)
          SHORT_EXPIRIES.includes?(name) && /\A(?:#{TIME})\z/i.matches?(value)
        end

        # Whether the capture is an answer that another one can be held against.
        private def readable?(detail : Store::FlowDetail) : Bool
          row = detail.row
          return false unless row.method == "GET" && row.status.in?(200, 206) && !detail.response_body_truncated?
          return false if (detail.response_body.try(&.size) || 0) < MIN_BODY
          return true unless page?(detail)
          text = detail.response_head.try { |head| decoded_text(head, detail.response_body) } || return false
          # The token in the address of a form (a new password) is checked when the form is sent.
          !SignIn.password_field.matches?(text) && !(text.bytesize < NOTICE && EXPIRED.matches?(text))
        end

        private def page?(detail : Store::FlowDetail) : Bool
          Gori::MediaType.html_document?(detail.row.content_type) || Gori::MediaType.json?(detail.row.content_type)
        end

        # As long as a page that only says so.
        NOTICE  = 4096
        EXPIRED = Utf8.tolerant(/\b(?:(?:link|url|request|token|signature) (?:has |is |was )?(?:already )?(?:expired|invalid|not valid)|(?:expired|invalid) (?:link|url|request|token|signature)|no longer (?:valid|available)|access denied)\b|만료(?:되|된)|유효하지 않|期限切れ|已过期|已過期/i)

        private def plain(name : String) : String
          name.scrub.downcase.delete("-_")
        end

        # A style sheet or a picture is for everyone, a picture that expires is not.
        private def meant_for_one?(detail : Store::FlowDetail, expiry : Bool) : Bool
          !static_file?(detail) || (expiry && !TEXT_ASSETS.has_key?(StaticAsset.extension(detail.row.target) || ""))
        end

        QUERY = [Miner::Location::Query]

        private def signature?(value : String) : Bool
          value.valid_encoding? && !value.starts_with?("eyJ") && VALUE.matches?(value)
        end

        # Every letter and digit of the signature replaced by the next one of its kind.
        private def tampered(value : String) : String
          head = STAMP.matches?(value) ? STAMP_HEAD.match(value).try(&.[0]) || "" : ""
          value = value.lchop(head)
          head + shifted(value)
        end

        private def shifted(value : String) : String
          hex = value.each_char.all?(&.hex?)
          upper = value.each_char.none?(&.ascii_lowercase?)
          value.gsub do |c|
            case c
            when '9'      then hex ? (upper ? 'A' : 'a') : '0'
            when 'z', 'Z' then c - 25
            when 'f', 'F' then hex ? '0' : c + 1
            else               c.ascii_alphanumeric? ? c + 1 : c
            end
          end
        end

        TITLES = 8

        private def key_string(detail : Store::FlowDetail, signed : Signed) : String
          parts = signed.path.split('/', remove_empty: true)
          trunk = Route.trunk(signed.path, media: true)
          last = StaticAsset.extension(signed.path).try { |ext| "*.#{ext}" } || Route.leaf(parts.last? || "")
          # A title may be one of many records or a part of the site, so a few of them are asked about.
          if trunk.size < parts.size - 1
            cut = parts[trunk.size]
            trunk << (cut.each_char.any?(&.ascii_number?) ? "*" : "*#{Digest::CRC32.checksum(cut) % TITLES}")
          end
          endpoint_key(detail, "GET", "/#{(trunk << last).join('/')}", tag: signed.slot.name)
        end
      end
    end
  end
end
