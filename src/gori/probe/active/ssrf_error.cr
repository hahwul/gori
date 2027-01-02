require "./types"
require "./evidence"
require "./ssrf_oast"
require "../../utf8"

module Gori
  module Probe
    module Active
      # SSRF that the answer itself gives away, for a project without an OAST listener. A parameter that
      # holds a URL gets one whose host is a made-up name under `.invalid`, which no resolver ever
      # answers (RFC 6761). A server that fetches it fails to look the name up, and many say so:
      # `getaddrinfo ENOTFOUND gq….invalid`, `Could not resolve host: gq….invalid`.
      #
      # The message has to name that host, in the words of a failed lookup. A page that prints the
      # parameter back has the name without the words, and a page about DNS has the words without the
      # name. Some runtimes leave the name out (`[Errno -2] Name or service not known`); their words count
      # when neither the captured answer nor the captured request sent again shows them.
      #
      # It proves the lookup, not the request behind it, and says so: a webhook form that looks a name
      # up to refuse internal addresses reads the same. Medium for that reason, where a callback
      # (`ssrf_oast`) is High.
      #
      # The parameter is chosen as `ssrf_oast` does, one per request, without those that say where the
      # browser goes next. The captured path, its extension and its scheme are kept, for a fetcher that looks at them.
      class SsrfError < SsrfOast
        # The host sent is this behind a canary.
        ZONE = ".invalid"

        def info : RuleInfo
          RuleInfo.new("ssrf_error", "Server-side request (DNS error in the answer)",
            "Points one URL parameter at a host that cannot exist and flags the server's own failed lookup of it in the " \
            "answer. Needs no OAST listener.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..2
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          surface, slot = fetched(detail, opts) || return nil
          InsertionPoints.dedup_key(info.id, detail, surface.method, surface.path, [slot])
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          surface, slot = fetched(detail, opts) || return nil
          canary = Miner::Canary.fresh
          change = InsertionPoints::Change.new(replace: elsewhere(slot.value.scrub, "#{canary}#{ZONE}"))
          requests = {[{slot, change}], InsertionPoints::NO_CHANGES}.map do |changes|
            request = InsertionPoints.build(detail, changes)
            slot.loc.query? ? request : Fuzz::ContentLength.sync(request, true)
          end
          Plan.new(requests[0], [Param.new(slot.loc.label, slot.name, canary, minted: true)],
            InsertionPoints.dedup_key(info.id, detail, surface.method, surface.path, [slot]), [requests[1]])
        end

        # The captured request goes out again only for a message without the name.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          text = answer(results[0]) || return true
          !named(text, plan.params[0].canary).nil? || unnamed(text).nil?
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          param = plan.params[0]
          text = answer(results[0]) || return [] of Detection
          words = named(text, param.canary) || unnamed(text) || return [] of Detection
          captured = detail.response_head.try { |head| decoded_text(head, detail.response_body) }
          return [] of Detection if captured.nil? || WORDS.matches?(captured)
          unless named(text, param.canary)
            again = results[1]?.try { |r| answer(r) }
            return [] of Detection if again.nil? || unnamed(again)
          end
          [Detection.new("ssrf_error", Category::ACTIVE, detail.row.host, detail.row.url,
            "Server looks up a host taken from a parameter (possible SSRF)", Store::Severity::Medium,
            "#{param.name.scrub} (#{param.location}): #{words.gsub(/\s+/, " ")}"[0, 120], detail.row.id)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # {surface, slot} of a parameter that the server itself may fetch, on a request whose answer has a body.
        private def fetched(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, InsertionPoints::Slot}?
          surface, slot = gate(detail, opts) || return nil
          return nil if surface.method == "HEAD" || navigation?(slot.key.scrub)
          {surface, slot}
        end

        # `value` with `host` in place of its own.
        private def elsewhere(value : String, host : String) : String
          return "#{host}#{value.strip[/[:\/?#].*\z/m]?}" unless Active.url_authority(value)
          scheme, slashes, rest = value.strip.partition("//")
          "#{scheme}#{slashes}#{host}#{rest[/[\/?#].*\z/m]? || "/"}"
        end

        private def answer(result : Repeater::Result) : String?
          decoded_text(result) if Evidence.complete?(result)
        end

        # A failed lookup in the words of the resolver or of the client behind it.
        LOOKUP = begin
          words = {
            "getaddrinfo", "ENOTFOUND", "EAI_AGAIN", "EAI_NONAME", "Name or service not known", "nodename nor servname provided",
            "Temporary failure in name resolution", "No address associated with hostname", "UnknownHostException",
            "(?:Could not|Couldn(?:'|&#0?39;)t|Can(?:'|&#0?39;)t|Cannot|Unable to) resolve host", "no such host is known",
            # Spring and reqwest, which wrap it
            "I/O error on [A-Z]{3,7} request for", "error sending request for url",
            "The remote name could not be resolved", "failed to lookup address information", "Failed to resolve host",
            "NameResolutionError", "ERR_NAME_NOT_RESOLVED", "\\(Bad hostname\\)", "[\\[(]Domain name not found[\\])]", "HostNotFoundError", "NXDOMAIN",
            "Unable to determine IP address from host name", "Failed to open TCP connection to", "php_network_getaddresses",
            "C-ares status is not",
            # Netty: `Failed to resolve 'gq….invalid' [A(1)] after 2 queries`
            "\\[(?:A\\(1\\)|AAAA\\(28\\))", "after \\d{1,2} quer(?:y|ies)",
          }.join('|')
          "(?:#{words})"
        end

        # Go's has the name inside: `dial tcp: lookup gq….invalid on 10.0.0.2:53: no such host`.
        # It puts some names in quotes, and a caller may ask for `www.` or `_sip._tcp.` in front of one.
        GO = "\\blookup #{QUOTE}(?:[\\w-]{1,16}\\.){0,2}%s\\.?#{QUOTE}(?: on [\\d.:\\[\\]a-f]{2,60}(?:%[\\w.-]{1,16}\\]?)?(?::\\d{1,5})?: |: (?:no such host|server misbehaving|i/o timeout|(?:read|write|dial) (?:udp|tcp)|Temporary failure|nodename nor|Name or service|getaddrinfo))"

        private QUOTE = "(?:\\\\?[\"']|&(?:quot|#0?3[49]);)?"

        # The words of runtimes whose message has no name in it, long enough to be no chance find.
        UNNAMED = Utf8.tolerant(/\bgetaddrinfo failed|\[Errno -?\d{1,5}\] (?:Name or service not known|Temporary failure in name resolution|nodename nor servname provided|getaddrinfo failed)|\bgetaddrinfo(?:\(3\))?: (?:Name or service not known|Temporary failure in name resolution|nodename nor servname provided|No address associated with hostname)|\b(?:Could not|Couldn(?:'|&#0?39;)t) resolve host ?name\b|\bNo such host is known\b|\bnodename nor servname provided, or not known|\bfailed to lookup address information|\bphp_network_getaddresses\b|\bnet::ERR_NAME_NOT_RESOLVED\b|\bjava\.nio\.channels\.UnresolvedAddressException\b/)

        # As far apart as the words and the name stand in one message.
        APART = 120

        private def unnamed(text : String) : String?
          UNNAMED.match(text).try(&.[0])
        end

        # The message around the name sent, when it is one of a failed lookup.
        private def named(text : String, canary : String) : String?
          bytes = text.to_slice
          from = 0
          MAX_ECHOES.times do
            at = AsciiBytes.index(bytes, canary.to_slice, from) || return nil
            from = at + canary.bytesize
            start = {at - APART, 0}.max
            around = Utf8.text(bytes[start, {from + ZONE.bytesize + APART, bytes.size}.min - start])
            NAMED.match(around).try { |m| return m[0] if m[0].includes?(canary) }
          end
          nil
        end

        MAX_ECHOES = 16

        # On one line or in the members of one JSON object, and in one element: not a heading "Could not
        # resolve host" over a form that has the value in its input.
        NAMED = begin
          name = "gq[0-9a-f]{8}\\.invalid"
          Utf8.tolerant(/#{GO.sub("%s", name)}|#{LOOKUP}(?:[^<>\n]|(?<=,)\n|(?<=,\r)\n){0,100}?#{name}|#{name}(?:[^<>\n]|(?<=,)\n|(?<=,\r)\n){0,60}?#{LOOKUP}/i)
        end

        # Its words alone: a page that had them before may print the name beside them.
        WORDS = Utf8.tolerant(/#{LOOKUP}|#{GO.sub("%s", "[^\\s:]{1,100}")}/i)
      end
    end
  end
end
