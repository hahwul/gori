require "uri"
require "../env"
require "../outbound"
require "../proxy/codec/http1"
require "./flow_request"
require "./plan"

module Gori::Repeater
  # Following a 3xx from a HAND-AUTHORED send: the Repeater tab's one-hop verb, `gori run send
  # -L` and MCP `send_request{follow_redirects}`. One implementation of the hop, and of the
  # chain the two headless surfaces walk; the TUI takes one hop per keypress (DESIGN.md §7,
  # 2026-11-29).
  #
  # A hop is the OPERATOR'S request with a target the REMOTE chose. So the request's own lines
  # are kept verbatim (P7) and only what the redirect changes is rewritten: the request line,
  # `Host` when the authority moves, the body and the headers that describe it when the method
  # table drops it, and the credential headers when the hop leaves the site. The `Location` is
  # remote text spliced into a request line, so it is refused rather than repaired when it
  # could frame (`Codec::Http1.request_token_safe?`) and refused when it carries text a send
  # seam would EXPAND (`Env.may_contain_tokens?`, the gate that seam itself runs): a target
  # reflecting `$ENV.SECRET` into `Location` must not make gori substitute the secret.
  #
  # The Fuzzer's follower (`Fuzz::Engine#follow_redirects`) is a different policy over the
  # same resolution — same-origin only, a minimal GET — and shares the helpers below rather
  # than a second copy of them.
  module Redirect
    # The chain a headless surface follows when the caller names no limit, and the most it
    # will take: the Fuzzer's `max_redirects` default, and a cap well past any real login flow.
    DEFAULT_LIMIT =  5
    MAX_LIMIT     = 20

    # The statuses whose `Location` is a redirect of THIS request (RFC 9110 §15.4). 300 offers
    # a choice, 304 is a cache answer and 305/306 are obsolete: none is followed.
    FOLLOWED = {301, 302, 303, 307, 308}

    # What a hop that leaves the site does not carry (curl's rule), in report order.
    CREDENTIAL_HEADERS = {"Cookie", "Authorization", "Proxy-Authorization", "X-Amz-Security-Token"}

    # The headers that describe a body, removed with it when the method table drops it.
    BODY_HEADERS = {"content-length", "content-type", "transfer-encoding", "content-encoding"}

    # The prefix a hop's own failure carries, so no surface reads it as the CALLER'S request
    # failing: the caller's request was answered (the 3xx), and the hop is a request gori chose
    # to make. The Fuzzer's `REDIRECT_HOP_REFUSED` wording.
    HOP_REFUSED = "redirect hop refused: "

    # One hop: the request to send, where to dial it, and what the surface reports about it.
    # `status`/`location` are the redirect that produced it. `url` is the URL the hop requests.
    # `cross_origin` is relative to the request it follows; `dropped` lists the credential
    # headers it did not carry (empty unless the hop left the site).
    record Hop, request : Bytes, scheme : String, host : String, port : Int32, target : String,
      url : String, status : Int32, location : String, cross_origin : Bool,
      dropped : Array(String), credentials_kept : Bool do
      # The dial origin as the Repeater tab's TARGET field spells it.
      def origin_target : String
        FlowRequest.build_target(scheme, host, port)
      end
    end

    # Why a redirect is not followed. The 3xx stays the result.
    record Refusal, status : Int32, location : String?, reason : String

    # The `Location` a response asks to be followed to, or the refusal. nil when the response
    # is not a redirect this module follows at all (not a 3xx in `FOLLOWED`): there is nothing
    # to refuse, the exchange simply ended.
    def self.location(response : Proxy::Codec::RawResponse) : String | Refusal?
      status = response.status
      return nil unless FOLLOWED.includes?(status)
      values = response.headers.get_all("location")
      return Refusal.new(status, nil, "the #{status} carries no Location") if values.empty?
      if values.size > 1
        return Refusal.new(status, values.first, "the #{status} carries #{values.size} Location headers")
      end
      values.first
    end

    # The next hop after `response`, which answered `request` dialled at scheme/host/port, or
    # the refusal, or nil when `response` is not a redirect to follow.
    #
    # `request` is the bytes to rebuild the hop from — the DRAFT a surface sends (a Repeater
    # tab's editor text, `Plan#bytes`), whose `$BIND`/`$GEN` tokens the hop's own send resolves
    # afresh. Its line terminators are kept, LF or CRLF, and so are blank lines before the
    # request line (found as the codec finds it, `Codec::Http1.request_line_start`).
    #
    # `base` is the request-target that was ANSWERED as it went out (the wire's, after the send
    # seam), which a relative reference resolves against; it defaults to `request`'s own. A
    # wire base is EXPANDED text: resolved into a target it is spliced back into a draft whose
    # send seam expands it again (a consumed `$$` escape, a bound value that itself reads as a
    # token), so such a target is refused when it carries token text (`token_refusal`).
    #
    # `expanded` is `request` after the surface's own env pass, when the draft still holds
    # `$ENV` text (the Repeater tab): the authority the request ADDRESSED is read off it, so a
    # `Host: $ENV.API` line is compared by the value it sends. The hop is still spliced into
    # `request`, and a `Host` line whose authority does not move is never rewritten.
    def self.next_hop(request : Bytes, scheme : String, host : String, port : Int32,
                      response : Proxy::Codec::RawResponse, base : String? = nil,
                      expanded : Bytes? = nil) : Hop | Refusal?
      loc = location(response)
      return loc unless loc.is_a?(String)
      hop(request, scheme, host, port, response.status, loc, base, expanded)
    end

    # `next_hop` for a status and `Location` already in hand.
    def self.hop(request : Bytes, scheme : String, host : String, port : Int32,
                 status : Int32, location : String, base : String? = nil,
                 expanded : Bytes? = nil) : Hop | Refusal
      loc = location.strip
      if why = location_refusal(status, location, loc)
        return why
      end
      start = Proxy::Codec::Http1.request_line_start(request)
      lines = head_lines(request, start)
      return Refusal.new(status, loc, "the request has no request line") if lines.empty?
      method, req_target, version = request_line(lines[0])
      addressed = addressed_authority(expanded.try { |e| head_lines(e) } || lines, scheme, host, port)
      a_host, a_port = authority_parts(addressed, scheme, host, port)
      dest = destination(status, loc, scheme, host, port, addressed, a_host, a_port, base || req_target)
      return dest if dest.is_a?(Refusal)
      if why = splice_refusal(status, loc, dest) || (token_refusal(status, loc, dest.target) if base)
        return why
      end

      same_site = same_site?(dest, scheme, host, port)
      new_method, drop_body = method_for(status, method)
      url = "#{dest.scheme}://#{dest.authority || addressed}#{dest.target}"
      line_target = req_target.includes?("://") ? url : dest.target
      bytes, dropped = rebuild(request, start, lines, new_method, line_target, version, dest.authority,
        drop_body, same_site)
      Hop.new(bytes, dest.scheme, dest.host, dest.port, dest.target, url, status, loc,
        !dest.same_origin, dropped, same_site)
    end

    # Where a hop goes: the dial origin, the request-target, the new `Host` value (nil when the
    # authority the request addressed does not move) and whether it is the same origin.
    private record Dest, scheme : String, host : String, port : Int32, target : String,
      authority : String?, same_origin : Bool

    # A `Location` refused before it is resolved: empty, or remote text that a send seam would
    # read as a token. The resolved target is checked as well only when its base is the WIRE's
    # (see `next_hop`). A base that is the draft's own (the Repeater tab) is the operator's
    # path, and a `$BIND.ID` they wrote there is theirs to resolve.
    private def self.location_refusal(status : Int32, raw : String, loc : String) : Refusal?
      return Refusal.new(status, raw, "the #{status} has an empty Location") if loc.empty?
      token_refusal(status, loc, loc)
    end

    # `text` — the `Location`, or a target resolved against a wire base — carries text the
    # hop's send seam would expand.
    private def self.token_refusal(status : Int32, loc : String, text : String) : Refusal?
      return nil unless Env.may_contain_tokens?(text) || text.includes?('§')
      Refusal.new(status, loc, "the Location carries text gori would expand as a token (#{Settings.env_prefix}…); follow it by hand")
    end

    private def self.destination(status : Int32, loc : String, scheme : String, host : String, port : Int32,
                                 addressed : String, a_host : String, a_port : Int32, base : String) : Dest | Refusal
      # Origin-form, the commonest answer: the same origin, the path verbatim.
      if loc.starts_with?('/') && !loc.starts_with?("//")
        return Dest.new(scheme, host, port, loc.partition('#')[0], nil, true)
      end
      uri = resolve(loc, scheme, addressed, base)
      return Refusal.new(status, loc, "the Location is not a URL gori can parse") unless uri
      # Any other relative reference (`next`, `?page=2`, `../up`) names the SAME origin by
      # definition, whatever port the request's `Host` spelled: resolved for its path alone.
      unless loc.starts_with?("//") || scheme?(loc)
        return Dest.new(scheme, host, port, request_target_of(uri), nil, true)
      end
      absolute_destination(status, loc, uri, scheme, host, port, a_host, a_port)
    end

    private def self.absolute_destination(status : Int32, loc : String, uri : URI, scheme : String, host : String,
                                          port : Int32, a_host : String, a_port : Int32) : Dest | Refusal
      nscheme = (uri.scheme || scheme).downcase
      unless nscheme.in?("http", "https")
        return Refusal.new(status, loc, "the Location's scheme #{nscheme.inspect} is not http or https")
      end
      h = uri.host
      return Refusal.new(status, loc, "the Location names no host") if h.nil? || h.empty?
      nport = uri.port || default_port(nscheme)
      return Refusal.new(status, loc, "the Location's port #{nport} is out of range") unless 1 <= nport <= 65535
      lhost = unbracket(h)
      if why = host_refusal(status, loc, nscheme, lhost, nport, request_target_of(uri))
        return why
      end
      same_origin = same_dial?(nscheme, lhost, nport, scheme, host, port, a_host)
      # `Host` is rewritten only when the authority the request addressed actually moves.
      authority = same_host?(lhost, a_host) && nport == a_port ? nil : FlowRequest.authority(nscheme, lhost, nport)
      Dest.new(nscheme, same_origin ? host : lhost, nport, request_target_of(uri), authority, same_origin)
    end

    # The host as `URI#host` percent-decoded it: `%24ENV.X` in the `Location` is a `$ENV.X` only
    # here, where the hop's TARGET, `Host` line and URL are written from it. The whole
    # destination is the response's, so it is checked whatever the base was.
    private def self.host_refusal(status : Int32, loc : String, scheme : String, host : String, port : Int32,
                                  target : String) : Refusal?
      return Refusal.new(status, loc, "the Location's host is not a plain host name or address") unless Url.plain_host?(host)
      token_refusal(status, loc, "#{FlowRequest.authority(scheme, host, port)}#{target}")
    end

    # Same origin is the dial origin OR the host the request addressed on the DIAL port, as the
    # Fuzzer reads it: the hop then dials the same socket address.
    private def self.same_dial?(nscheme : String, nhost : String, nport : Int32, scheme : String,
                                host : String, port : Int32, a_host : String) : Bool
      nscheme == scheme && nport == port && (same_host?(nhost, host) || same_host?(nhost, a_host))
    end

    # The spliced target goes into a request line gori writes: the same rule as every other
    # remote-chosen request-line token (#397). The host has its own, `host_refusal`.
    private def self.splice_refusal(status : Int32, loc : String, dest : Dest) : Refusal?
      unless Proxy::Codec::Http1.request_token_safe?(dest.target)
        return Refusal.new(status, loc, "the Location resolves to a target with whitespace or control bytes")
      end
      nil
    end

    # Same SITE keeps the credentials: the same origin, or the DIAL host upgraded from http to
    # https on the default ports. Not a match on the `Host` header's name alone: a request
    # dialling a pinned address (`http://10.0.0.5`, `Host: shop.example.com`) upgraded to
    # `https://shop.example.com` dials whatever that name resolves to, which is another site.
    private def self.same_site?(dest : Dest, scheme : String, host : String, port : Int32) : Bool
      return true if dest.same_origin
      scheme == "http" && dest.scheme == "https" && port == 80 && dest.port == 443 && same_host?(dest.host, host)
    end

    # The method a hop goes out as, and whether its body is dropped (RFC 9110 §15.4): 303 asks
    # for a GET of the answer (a HEAD stays a HEAD); 301/302 turn a POST into a GET as every
    # client does; 307/308 keep the method and the body byte-for-byte.
    def self.method_for(status : Int32, method : String) : {String, Bool}
      case status
      when 303
        {method == "HEAD" ? "HEAD" : "GET", true}
      when 301, 302
        method == "POST" ? {"GET", true} : {method, false}
      else
        {method, false}
      end
    end

    # ── resolution, shared with `Fuzz::Engine#follow_redirects` ─────────────────────────

    # The absolute URI `loc` names, resolved against the request that was answered (`target`,
    # addressed at `authority`), or nil when it does not parse. A network-path `//host/x` is
    # resolved against the request's own scheme (RFC 3986 §4.2). A fragment never reaches a
    # request-target: `request_target_of` reads path and query alone.
    def self.resolve(loc : String, scheme : String, authority : String, target : String) : URI?
      loc = "#{scheme}:#{loc}" if loc.starts_with?("//")
      base_uri(scheme, authority, target).resolve(loc)
    rescue
      nil
    end

    # The absolute URI the last request went to, for `URI#resolve`. An origin-form target hangs
    # off the authority the request addressed; an absolute-form one already is a URI; anything
    # else (`*`, a garbled line) resolves from the root, the least surprising base there is.
    def self.base_uri(scheme : String, authority : String, target : String) : URI
      root = "#{scheme}://#{authority}/"
      abs = if target.starts_with?('/')
              "#{scheme}://#{authority}#{target}"
            elsif target.includes?("://")
              target
            else
              root
            end
      (URI.parse(abs) rescue nil) || URI.parse(root)
    end

    # `uri`'s path and query as a request-target (`/` for an empty path).
    def self.request_target_of(uri : URI) : String
      p = uri.path
      p = "/" if p.empty?
      uri.query ? "#{p}?#{uri.query}" : p
    end

    # `uri`'s host and port against `host`/`port`, case-insensitively, IPv6 brackets ignored on
    # both sides and a missing port read as `sc`'s default.
    def self.same_authority?(uri : URI, sc : String, host : String, port : Int32) : Bool
      unbracket(uri.host || "").downcase == unbracket(host).downcase && (uri.port || default_port(sc)) == port
    end

    def self.unbracket(h : String) : String
      h.starts_with?('[') && h.ends_with?(']') ? h[1..-2] : h
    end

    def self.default_port(sc : String) : Int32
      sc == "https" ? 443 : 80
    end

    # ── the chain a headless surface walks ──────────────────────────────────────────────

    # One followed hop and how it went: `result` is nil when the hop never left gori (scope,
    # Sandbox or the request budget refused it). `flow_id` is the History row a surface wrote,
    # and `response_saved` whether the hop's response landed on it.
    record Step, hop : Hop, result : Result?, error : String?, flow_id : Int64?, withheld_slot : String?,
      response_saved : Bool = false

    # What a surface's recorder reports for a hop: the History row, and whether the response
    # landed on it.
    alias Recorded = {Int64, Bool}

    # A walked chain: each hop, the LAST REAL RESPONSE (`final`, the caller's own answer when no
    # hop got one) and, when it ended before a non-redirect answer, why (`stopped`).
    class Chain
      getter steps = [] of Step
      getter final : Result
      getter stopped : String?
      getter limit : Int32

      def initialize(@final : Result, @limit : Int32)
      end

      protected def add(step : Step) : Nil
        @steps << step
      end

      protected def final=(@final : Result) : Result
      end

      protected def stop(why : String) : Nil
        @stopped = why
      end
    end

    # Follow `first` — the answer `plan` got for the `wire` it sent — up to `limit` hops, each
    # sent through the hop's own plan (`Plan#for_redirect`): the sender's transport, timeout,
    # TLS preset, host overrides and seam flags, the request budget. `elsewhere` is the
    # Outbound for a hop to an origin the CALLER did not name: a scope waiver covers the target
    # it was given for and never one the response chose, so a surface hands a gate without it.
    # The yield is the surface's recorder for each hop that went out: it gets the History row
    # `before` wrote, if any, and returns the row and whether the response landed on it
    # (`Recorded`). It must not raise: the hop already went out. `before` runs on the hop's wire
    # before it is sent, for a surface whose audit row must exist first (MCP): a String back is
    # why the hop must not go out, and ends the chain with it as the note.
    def self.follow(plan : Plan, wire : Bytes, first : Result, limit : Int32,
                    elsewhere : Proc(Gori::Outbound), cancel : Proc(Bool)? = nil,
                    before : Proc(Plan, Bytes, Int64 | String?)? = nil,
                    & : Hop, Plan, Bytes, Result, Int64? -> Recorded?) : Chain
      chain = Chain.new(first, limit.clamp(0, MAX_LIMIT))
      named = {plan.scheme, plan.host.downcase, plan.port}
      named_ob = plan.sender.outbound
      other_ob = nil.as(Gori::Outbound?)
      current = plan
      request = plan.bytes
      base = Gori::Outbound.request_target(wire)
      result = first
      loop do
        break if result.error
        resp = result.response
        break unless resp
        step = next_hop(request, current.scheme, current.host, current.port, resp, base)
        break if step.nil?
        if step.is_a?(Refusal)
          chain.stop("not followed: #{step.reason}")
          break
        end
        if chain.steps.size >= chain.limit
          chain.stop("stopped at the redirect limit (#{chain.limit})")
          break
        end
        if cancel.try(&.call)
          chain.stop("cancelled")
          break
        end
        hop = step
        ob = {hop.scheme, hop.host.downcase, hop.port} == named ? named_ob : (other_ob ||= elsewhere.call)
        hp = current.for_redirect(hop, ob)
        withheld = hp.withheld_slot
        if why = preflight_refusal(hp)
          chain.add(Step.new(hop, nil, why, nil, withheld))
          chain.stop("#{HOP_REFUSED}#{why}")
          break
        end
        if why = hp.admit(cancel)
          chain.add(Step.new(hop, nil, why, nil, withheld))
          chain.stop("#{HOP_REFUSED}#{why}")
          break
        end
        hop_wire = hp.wire_bytes
        recorded = before.try(&.call(hp, hop_wire))
        if recorded.is_a?(String)
          ob.refund(1)
          chain.add(Step.new(hop, nil, recorded, nil, withheld))
          chain.stop("#{HOP_REFUSED}#{recorded}")
          break
        end
        hop_result = hp.send_wire(hop_wire, cancel, admitted: true)
        flow_id, saved = unpack(yield hop, hp, hop_wire, hop_result, recorded)
        if err = hop_result.error
          # The last good response stays the result, with the hop's failure as a NOTE: the
          # 3xx in hand is the caller's answer, and the hop is a request gori chose to make.
          chain.add(Step.new(hop, hop_result, err, flow_id, withheld, saved))
          chain.stop("#{HOP_REFUSED}#{err}")
          break
        end
        chain.add(Step.new(hop, hop_result, nil, flow_id, withheld, saved))
        chain.final = hop_result
        current = hp
        request = hop.request
        base = Gori::Outbound.request_target(hop_wire)
        result = hop_result
      end
      chain
    end

    # A recorder's answer as the step's {flow_id, response_saved}: nothing recorded is neither.
    private def self.unpack(rec : Recorded?) : {Int64?, Bool}
      rec ? {rec[0].as(Int64?), rec[1]} : {nil.as(Int64?), false}
    end

    # Layer 1 on the hop's own Outbound, judged on the host the hop dials, then Layer 2 — asked
    # before the budget slot and the wire pass, so a refused hop mints nothing and runs no
    # session refresh. The sender asks both again on the wire.
    #
    # Layer 2 is the SWEEP rule (`sweep_block`: Sandbox and the exclude rules), not a send's. A
    # hand-authored send passes an exclude because a person chose its target; nobody chose a
    # chained hop's, the response did. So an exclude stops it even on the origin the caller
    # named and under their waiver. The Repeater tab's single Follow press is a hand-authored
    # send (the operator read the `Location` and chose it) and does not come here.
    def self.preflight_refusal(plan : Plan) : String?
      ob = plan.sender.outbound
      target = (b = plan.scope_requests.first?) ? Gori::Outbound.request_target(b) : "/"
      verdict = ob.check_request(plan.scheme, plan.host, target, plan.port)
      return ob.refusal(verdict) if verdict.blocked?
      ob.sweep_block(plan.scheme, plan.host, target, plan.port) || plan.refusal
    end

    # ── request rebuilding ──────────────────────────────────────────────────────────────

    # The head's lines from the request line on (`start`, default where the codec finds it),
    # each with its own terminator, up to and including the blank line.
    private def self.head_lines(request : Bytes, start : Int32 = Proxy::Codec::Http1.request_line_start(request)) : Array(Bytes)
      head = request[0, Env.head_body_boundary(request)]
      lines = [] of Bytes
      i = start
      while i < head.size
        nl = head.index(0x0a_u8, i)
        stop = nl ? nl + 1 : head.size
        lines << head[i, stop - i]
        i = stop
      end
      lines
    end

    private def self.blank?(line : Bytes) : Bool
      (line.size == 1 && line[0] == 0x0a_u8) || (line.size == 2 && line[0] == 0x0d_u8 && line[1] == 0x0a_u8)
    end

    # The line's terminator (`\r\n`, `\n` or none) and its content without it.
    private def self.split_eol(line : Bytes) : {Bytes, Bytes}
      n = line.size
      n -= 1 if n > 0 && line[n - 1] == 0x0a_u8
      n -= 1 if n > 0 && line[n - 1] == 0x0d_u8
      {line[0, n], line[n, line.size - n]}
    end

    # {method, request-target, version or nil} off a request line.
    private def self.request_line(line : Bytes) : {String, String, String?}
      content, _ = split_eol(line)
      parts = String.new(content).split
      method = parts[0]? || "GET"
      target = parts[1]? || "/"
      {method, target, parts.size >= 3 ? parts[-1] : nil}
    end

    # A header line's name, lowercased, or nil for a continuation (obs-fold) or a line with no colon.
    private def self.header_name(line : Bytes) : String?
      return nil if line.empty? || line[0] == 0x20_u8 || line[0] == 0x09_u8
      colon = line.index(':'.ord.to_u8) || return nil
      String.new(line[0, colon]).strip.downcase
    end

    private def self.header_value(line : Bytes) : String
      content, _ = split_eol(line)
      colon = content.index(':'.ord.to_u8) || return ""
      String.new(content[colon + 1, content.size - colon - 1]).strip
    end

    # The authority the request ADDRESSED: its single `Host:` value when that is a bare,
    # request-token-safe authority, else the dial origin's (`Fuzz::Engine#request_authority`'s
    # rule without its template clause, which has no meaning for one hand-authored request).
    private def self.addressed_authority(lines : Array(Bytes), scheme : String, host : String, port : Int32) : String
      dial = FlowRequest.authority(scheme, host, port)
      hosts = lines[1..].take_while { |l| !blank?(l) }.select { |l| header_name(l) == "host" }
      return dial unless hosts.size == 1
      h = header_value(hosts[0])
      return dial if h.empty? || !Proxy::Codec::Http1.request_token_safe?(h)
      uri = URI.parse("#{scheme}://#{h}/") rescue nil
      bare = uri && uri.host.presence && uri.user.nil? && uri.path == "/" && uri.query.nil? && uri.fragment.nil?
      bare ? h : dial
    end

    # {host (unbracketed), port} of an authority the request addressed under `scheme`, falling
    # back to the dial origin's when it does not parse.
    private def self.authority_parts(authority : String, scheme : String, host : String, port : Int32) : {String, Int32}
      uri = URI.parse("#{scheme}://#{authority}/") rescue nil
      h = uri.try(&.host).presence
      return {host, port} unless uri && h
      {unbracket(h), uri.port || default_port(scheme)}
    end

    # Does `loc` open with a URI scheme (RFC 3986 §3.1: ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )
    # then ":")? Byte-wise: a `Location` is remote bytes and may not be valid UTF-8.
    private def self.scheme?(loc : String) : Bool
      loc.each_byte.with_index do |b, i|
        return i > 0 if b == ':'.ord
        return false unless b.unsafe_chr.ascii_letter? || (i > 0 && (b.unsafe_chr.ascii_number? || b.in?('+'.ord, '-'.ord, '.'.ord)))
      end
      false
    end

    private def self.same_host?(a : String, b : String) : Bool
      unbracket(a).compare(unbracket(b), case_insensitive: true) == 0
    end

    # Does the header `name` stay off the hop? A credential line on a hop that leaves the site
    # (recorded in `dropped`), or a body-describing line when the body goes.
    private def self.dropped_line?(name : String, keep_credentials : Bool, drop_body : Bool,
                                   dropped : Set(String)) : Bool
      if !keep_credentials && (cred = CREDENTIAL_HEADERS.find { |c| c.downcase == name })
        dropped << cred
        return true
      end
      drop_body && BODY_HEADERS.includes?(name)
    end

    # `line`, a `Host` header, with its value replaced by `authority`: the name as written and
    # the line's own terminator kept.
    private def self.write_host(io : IO, line : Bytes, authority : String) : Nil
      colon = line.index!(':'.ord.to_u8)
      _, eol = split_eol(line)
      io.write(line[0, colon])
      io << ": " << authority
      io.write(eol)
    end

    # The hop's bytes: `request` with a new request line, `Host` rewritten when `authority` is
    # set, the credential lines removed unless `keep_credentials`, and the body plus its
    # describing headers removed when `drop_body`. Every other line goes out as written, the
    # blank lines before the request line (`start`) included.
    private def self.rebuild(request : Bytes, start : Int32, lines : Array(Bytes), method : String,
                             target : String, version : String?, authority : String?, drop_body : Bool,
                             keep_credentials : Bool) : {Bytes, Array(String)}
      io = IO::Memory.new(request.size + 64)
      io.write(request[0, start])
      _, eol = split_eol(lines[0])
      io << method << ' ' << target
      io << ' ' << version if version
      io.write(eol)
      dropped = Set(String).new
      skipping = false
      in_head = true
      lines[1..].each do |line|
        if in_head && blank?(line)
          in_head = false
          io.write(line)
          next
        end
        unless in_head
          io.write(line)
          next
        end
        name = header_name(line)
        if name.nil?
          # A continuation belongs to the header above it: it goes where that one went.
          io.write(line) unless skipping
          next
        end
        skipping = dropped_line?(name, keep_credentials, drop_body, dropped)
        next if skipping
        if name == "host" && (a = authority)
          write_host(io, line, a)
        else
          io.write(line)
        end
      end
      boundary = Env.head_body_boundary(request)
      io.write(request[boundary, request.size - boundary]) if !drop_body && boundary < request.size
      {io.to_slice, CREDENTIAL_HEADERS.select { |c| dropped.includes?(c) }.to_a}
    end
  end
end
