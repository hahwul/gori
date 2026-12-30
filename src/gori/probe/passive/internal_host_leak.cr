require "./rule"
require "./body_leaks"

module Gori
  module Probe
    module Passive
      # Internal network names disclosed in RESPONSE HEADERS (category "infoleak"). `BodyLeaks`
      # already scans the response BODY for RFC 1918 addresses; the header block was the half
      # nobody read, and it is where a reverse proxy actually leaks its topology:
      # `X-Backend-Server: web03.corp`, `Via: 1.1 cache01.internal`, `Location: http://10.2.0.7:8080/…`,
      # a CSP naming a build-time host. Each one hands an attacker a map of the estate behind the
      # edge — hostnames to try in an SSRF, ranges to aim a pivot at — that they cannot otherwise see.
      #
      # Distinct code from `private_ip_leak` on purpose. A header is emitted by the INFRASTRUCTURE
      # and is on every response the route touches, where a body hit is emitted by the application
      # and is usually one page; folding them into one issue would bury a single leaked address in a
      # host-wide "the proxy tags everything" group, and the two have different owners and fixes.
      class InternalHostLeak < Rule
        def info : RuleInfo
          RuleInfo.new("internal_host_leak", "Internal host disclosed in a response header",
            "Scans response headers for RFC 1918 addresses and internal-only hostnames (.local, .internal, .corp, …).",
            Category::INFOLEAK)
        end

        # The private-IP shape, from its one home in `BodyLeaks` — same ranges, same guards against
        # matching inside a version string, and no second spelling to drift.
        class_getter private_ip : Regex { BodyLeaks.private_ip }

        # A hostname whose last label is a name that only resolves inside a network: mDNS `.local`,
        # the `.internal` / `.intranet` / `.lan` / `.corp` / `.localdomain` conventions.
        #
        # The trailing guard is `(?![\w.-])`, NOT `\b`: a `\b` is satisfied by the hyphen in
        # `api.internal-tools.example.com`, which is an ordinary public name and would have been a
        # standing false positive. The leading guard is the mirror, so `x.corp.example.com` (where
        # `corp` is not the last label) stays out too.
        #
        # A policy may name the zone (`*.corp.internal`), which is read without its `*.`.
        class_getter internal_host : Regex { /(?<![\w-]|[^*]\.)(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)++(?:local|internal|intranet|lan|corp|localdomain)(?![\w.-])/i }

        # Its last label with the dot, which PCRE has a literal to skip to: 4x cheaper on a head that
        # holds none, as nearly every one does.
        class_getter internal_suffix : Regex { /\.(?:local|internal|intranet|lan|corp|localdomain)(?![\w.-])/i }

        # EC2 names a host after its private address, with no suffix at all where it is asked for
        # its own name (`ip-10-0-12-34`). Behind a single `/` it is a page about one
        # (`/blog/ip-192-168-1-1/`).
        class_getter ec2_host : Regex { /(?:(?<=\/\/)|(?<![\w.\/-]))ip-(?:10-\d{1,3}|172-(?:1[6-9]|2\d|3[01])|192-168)-\d{1,3}-\d{1,3}(?![\w.-])/i }

        # The host a redirect leads to, or a front-end server of Exchange, by a name without a dot, which
        # only the network behind it knows (`Location: http://backend:8080/login`).
        class_getter bare_host : Regex { /^(?:(?:Content-)?Location:|Refresh:[ \t]*+\d{0,5}+[ \t]*+;[ \t]*+url=)[ \t]*["']?https?:\/\/([a-z][a-z0-9_-]{0,62})(?::\d{1,5})?(?=[\/?#\r\n]|\z)|^X-(?:FE|BE)Server:[ \t]*([a-z][a-z0-9-]{0,62})(?=[ \t]*(?:[\r\n]|\z))/im }

        # Distinct (header, value) leaks reported per response. A proxy chain can stamp the same
        # address into half a dozen headers; the group accumulates evidence across flows anyway, so
        # a few per response is plenty and keeps one chatty route from filling the row.
        MAX_REPORTED = 3

        # Hop-by-hop / forwarding headers that name the CLIENT, not the estate behind the edge.
        # A tester on 10/8 would otherwise raise this finding on every captured response the
        # origin (or a CDN) stamped X-Forwarded-For onto.
        CLIENT_IP_HEADERS = Set{
          "x-forwarded-for", "x-real-ip", "x-client-ip", "forwarded",
          "cf-connecting-ip", "true-client-ip", "x-cluster-client-ip",
          "x-remote-addr", "remote-addr", "x-your-ip", "x-original-forwarded-for", "x-envoy-external-address",
          "fastly-client-ip", "x-azure-clientip", "x-forwarded-client-ip", "x-request-ip",
        }

        # Where four numbers are a version and not an address: the whole value of a header named for
        # one, or behind a product's name (`WebLogic/10.3.6.0`, `WebLogic Server 10.3.6.0`).
        class_getter version_header : Regex { /(?:version|build|revision|release|-ver)(?:-(?:number|id|tag))?\z/i }
        class_getter product_header : Regex { /\A(?:server|x-powered-by|x-generator)\z/i }
        class_getter product_before : Regex { /[A-Za-z](?:\/|[ \t]+)\z/ }

        # The backend an F5 BIG-IP writes into its persistence cookie: the address and the port as
        # little-endian numbers, or the address in hex behind a route domain.
        class_getter bigip : Regex { /(?:=(\d{8,10})\.(\d{1,5})\.0000(?![\w.])|=rd\d{1,5}o0{20}ffff([0-9a-f]{8})o(\d{1,5})(?!\w))/i }

        def each_time? : Bool
          true
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response
          head = ctx.response_head_text
          return if head.nil? || head.empty?
          # One pass over the head — ~1 KiB, already materialised and memoised on Context — decides
          # whether it is worth splitting into lines at all. Iterating the parsed HeaderList instead
          # would run two PCRE calls per header (~30 on an ordinary response) where this runs two.
          return unless InternalHostLeak.private_ip.matches?(head) ||
                        (InternalHostLeak.internal_suffix.matches?(head) && InternalHostLeak.internal_host.matches?(head)) ||
                        InternalHostLeak.ec2_host.matches?(head) || InternalHostLeak.bigip.matches?(head) ||
                        InternalHostLeak.bare_host.matches?(head)
          reported = 0
          asked = Asked.new(ctx)
          seen = Set(String).new
          # Skip the status line: it is the only line that is not a header, and a reason phrase
          # carries no host.
          head.each_line.skip(1).each do |line|
            break if reported >= MAX_REPORTED
            colon = line.index(':')
            next if colon.nil? || colon == 0
            name = line[0...colon].strip
            next if name.empty? || gori_marker?(name)
            # `Content-Disposition` names a file, not a host (`settings.local`).
            next if CLIENT_IP_HEADERS.includes?(name.downcase) || name.compare("Content-Disposition", case_insensitive: true) == 0
            value = line[(colon + 1)..].strip
            next if value.empty?
            token = foreign_token(name, unescaped(value), ctx.host, asked) || bare_name(line, ctx.host, asked) || next
            evidence = "#{safe(name)}: #{safe(token)}"
            next unless seen.add?(evidence)
            acc << Detection.new("internal_host_leak", Category::INFOLEAK, ctx.host, ctx.url,
              "Internal host disclosed in a response header", Store::Severity::Low,
              evidence, ctx.fid)
            reported += 1
          end
        end

        # What the request named itself, which its answer does not disclose. Read when there is a name to ask about.
        private class Asked
          @known = {} of String => Bool

          def initialize(@ctx : Context)
          end

          private getter text : String { BodyLeaks.sent(@ctx, {"Origin", "Referer"}) }

          # Each name costs a search, so of a header that lists thousands only the first are looked up.
          def about?(name : String) : Bool
            known = @known[name]?
            return known unless known.nil?
            return true if @known.size >= BodyLeaks::MAX_ASKED
            @known[name] = BodyLeaks.names?(text, name)
          end

          # A name without a dot is a word of any path (`/api/users`): there it has to stand as a host.
          def about_host?(name : String) : Bool
            Utf8.tolerant(/\/\/#{Regex.escape(name)}(?=[:\/?#\s"&]|\z)/i).matches?(text)
          end
        end

        # `?redirect_uri=https%3A%2F%2Fapp.corp.local%2Fcb`, whose escape is no part of the name.
        private def unescaped(value : String) : String
          value.includes?('%') ? value.gsub(/%3A/i, ":").gsub(/%2F/i, "/") : value
        end

        # gori writes its own `X-Gori-*` marker lines into a stored head (the h2 pseudo-header
        # projection, a short-circuit stamp, a Discover provenance tag). Reporting on them would be
        # reporting on our own bytes as if they were the target's — the refusal `Passive.analyze`
        # already makes for a short-circuited flow, applied at header granularity.
        # The flow's own host, or a parent domain of it (a cookie `Domain=`), is the name the
        # operator is already browsing: on an intranet target every redirect and cookie would
        # otherwise "disclose" the target itself. A sibling host is still a disclosure.
        private def foreign_token(name : String, value : String, host : String, asked : Asked) : String?
          value.scan(InternalHostLeak.private_ip) do |m|
            next if version?(name, value, m)
            return m[0] unless own_name?(m[0], host) || BodyLeaks::NETWORK_NAMES.includes?(m[0]) || asked.about?(m[0])
          end
          value.scan(InternalHostLeak.internal_host) { |m| return m[0] unless own_name?(m[0], host) || asked.about?(m[0]) }
          value.scan(InternalHostLeak.ec2_host) { |m| return m[0] unless own_name?(m[0], host) || asked.about?(m[0]) }
          bigip_backend(name, value)
        end

        private def bare_name(line : String, host : String, asked : Asked) : String?
          return unless m = InternalHostLeak.bare_host.match(line)
          token = m[1]? || m[2]
          token unless token.compare("localhost", case_insensitive: true) == 0 || own_name?(token, host) || asked.about_host?(token)
        end

        private def version?(name : String, value : String, m : Regex::MatchData) : Bool
          return true if m[0] == value && InternalHostLeak.version_header.matches?(name)
          InternalHostLeak.product_header.matches?(name) && InternalHostLeak.product_before.matches?(m.pre_match)
        end

        # `BIGipServerweb=1677787402.20480.0000` is 10.1.1.100:80.
        private def bigip_backend(name : String, value : String) : String?
          return unless name.compare("Set-Cookie", case_insensitive: true) == 0
          return unless m = InternalHostLeak.bigip.match(value)
          if digits = m[1]?
            number = digits.to_u32? || return
            port = (m[2].to_u16? || return).byte_swap
            octets = (0..3).map { |i| (number >> (8 * i)) & 0xff }
          else
            port = m[4].to_u16? || return
            octets = (0..3).map { |i| m[3][2 * i, 2].to_u32(16) }
          end
          address = octets.join('.')
          "#{address}:#{port} (BIG-IP cookie)" if InternalHostLeak.private_ip.matches?(address)
        end

        private def own_name?(token : String, host : String) : Bool
          t = token.downcase
          h = host.downcase.lchop('[').rchop(']')
          t == h || h.ends_with?(".#{t}")
        end

        private def gori_marker?(name : String) : Bool
          name.size >= 7 && name[0, 7].compare("x-gori-", case_insensitive: true) == 0
        end

        # Header names and matched hosts land in stored evidence and in the TUI. Both are ASCII by
        # construction here, so the scrub is a guard rather than a lossy step; the cap keeps a
        # hostile header from bloating the row. Contains no ", ", so the evidence survives the
        # accumulate-across-flows merge (`Store.merge_evidence`) intact.
        private def safe(s : String) : String
          cleaned = s.scrub.gsub(/[^\x20-\x7e]/, "").gsub(", ", " ")
          cleaned.size > 64 ? cleaned[0, 64] : cleaned
        end
      end
    end
  end
end
