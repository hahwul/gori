require "uri"
require "uri/punycode"
require "./url"
require "./ip_fold"

module Gori
  # The URLs a scope GATE judges beside the one a request was sent with: how an origin would most
  # likely resolve it. Exclude rules are written for the resource (`https://shop.test/admin`), and
  # a client — or an agent working for one — reaches the same resource through spellings an
  # origin folds: `/app/../admin`, `/%2e%2e/admin`, `//admin`, `/admin;jsessionid=x/`,
  # `/x/..;/admin`, `\admin`, `/x/..%2Fadmin`, `HTTPS://User@Shop.Test.:443/admin`, an IDN host
  # in Unicode, `[::ffff:10.0.0.5]` for `10.0.0.5`. Judged on the wire spelling alone, each walked
  # past an exclude, or past an include for one path into another (`/api/../admin` under an
  # include for `/api/`).
  #
  # This is judgement only (P7): the request still goes out as written. `Scope` asks about every
  # spelling `judged` names, and an exclude matching any of them blocks, so the extra spellings
  # can only ever block more (see `Scope#sandbox_blocks_request?` for the include side).
  module ScopeUrl
    # How many rounds of percent-decoding the decoded spelling applies. Two covers a
    # double-encoded `%252e%252e` (`%2e%2e`, then `..`), which some frameworks and every stack of
    # two decoding layers produce. Bounded so a target cannot make the gate loop.
    DECODE_ROUNDS = 2

    # A resolved URL and how many dot segments (`.` / `..`) its path held.
    record Resolved, url : String, dots : Int32

    # Every spelling the Sandbox judges ONE request URL under (`url` itself is `raw`):
    #
    #   folded    the origin's view (`resolve` with `fold`): authority folded, unreserved
    #             escapes decoded, `;params` dropped, dot segments and `//` resolved. The
    #             fragment is dropped, as nearly every server drops it.
    #   literal   the same path RESOLUTION with every surviving segment kept as the client spelled
    #             it — what an include written in that spelling (`/m;v=1/`, `/%7Euser/`) matches.
    #             Its authority is folded like `folded`'s: a host is one name whatever its case.
    #   kept      `folded`/`literal` again with a `#` read as an ordinary path character, for the
    #             servers that do (a raw `#` in a request-target is invalid, so nothing legitimate
    #             depends on it); nil when the path holds no `#`.
    #   decoded   the path fully percent-decoded (`DECODE_ROUNDS`), so `%2F`, `%5C` and `%25`
    #             take part in the resolution, then folded — the view of an origin that decodes
    #             before it resolves (Python's `http.server`, nginx). nil without a `%`.
    #             `decoded_kept` is its `#`-as-path twin.
    #
    # `decoded_exposes_dots` says decoding revealed dot segments `folded` did not see.
    record Judged, raw : String, folded : String, literal : String,
      folded_kept : String?, literal_kept : String?,
      decoded : String?, decoded_kept : String?, decoded_exposes_dots : Bool do
      # Every spelling, once: what an EXCLUDE is tested against.
      def all : Array(String)
        list = [raw, folded, literal]
        folded_kept.try { |u| list << u }
        literal_kept.try { |u| list << u }
        decoded.try { |u| list << u }
        decoded_kept.try { |u| list << u }
        list.uniq!
      end
    end

    # `url` normalized, or nil when that is `url` itself (or `url` has no authority).
    def self.normal(url : String) : String?
      r = resolve(url, fold: true) || return nil
      r.url == url ? nil : r.url
    end

    # The spellings `Judged` describes, or nil when `url` has no authority.
    def self.judged(url : String) : Judged?
      folded = resolve(url, fold: true) || return nil
      literal = resolve(url, fold: false) || return nil
      hash = fragment_in_path?(url)
      folded_kept = hash ? resolve(url, fold: true, keep_fragment: true).try(&.url) : nil
      literal_kept = hash ? resolve(url, fold: false, keep_fragment: true).try(&.url) : nil
      decoded = decoded_kept = nil
      exposes = false
      if url.includes?('%') && (d = resolve(url, fold: true, decode: true))
        decoded = d.url
        exposes = d.dots > folded.dots
        decoded_kept = resolve(url, fold: true, keep_fragment: true, decode: true).try(&.url) if hash
      end
      Judged.new(url, folded.url, literal.url, folded_kept, literal_kept, decoded, decoded_kept, exposes)
    end

    # `url` resolved: `fold` folds the authority and every segment's spelling (else both stay as
    # the client wrote them and only the dot segments and empty segments are resolved),
    # `keep_fragment` reads a `#` as a path character, `decode` fully percent-decodes the path
    # first. nil when `url` has no authority.
    def self.resolve(url : String, *, fold : Bool, keep_fragment : Bool = false, decode : Bool = false) : Resolved?
      return nil unless span = Url.authority_span(url)
      bytes = url.to_slice
      rest = String.new(bytes[span.auth_end, bytes.size - span.auth_end]).scrub
      rest = rest.split('#', 2).first unless keep_fragment
      path, sep, query = rest.partition('?')
      path = full_decode(path) if decode
      resolved, dots = resolve_path(path, fold || decode)
      built = String.build do |io|
        write_folded_authority(io, url, span)
        io << resolved << sep << query
      end
      Resolved.new(built, dots)
    end

    # `url` with only its authority folded (scheme and host lowercased, a userinfo and a default
    # port dropped, IDN and IPv4 spellings folded) and everything after it exactly as sent, or nil
    # when that is `url` itself. The "as sent" spelling a regex rule reads: hosts are
    # case-insensitive, paths are not.
    def self.fold_authority(url : String) : String?
      return nil unless span = Url.authority_span(url)
      bytes = url.to_slice
      built = String.build do |io|
        write_folded_authority(io, url, span)
        io.write(bytes[span.auth_end, bytes.size - span.auth_end])
      end
      built == url ? nil : built
    end

    # Is there a `#` before the query (where it can change which path a `#`-literal server
    # resolves)? A `#` after the `?` sits in the query either way.
    private def self.fragment_in_path?(url : String) : Bool
      return false unless hash = url.index('#')
      q = url.index('?')
      q.nil? || hash < q
    end

    private def self.write_folded_authority(io : IO, url : String, span : Url::AuthoritySpan) : Nil
      bytes = url.to_slice
      scheme = String.new(bytes[0, span.scheme_end]).downcase
      io << scheme << "://" << host(String.new(bytes[span.host_start, span.host_end - span.host_start]))
      port = span.port_start.try { |ps| String.new(bytes[ps, span.auth_end - ps]) }
      io << ':' << port unless port.nil? || port.empty? || port.to_i? == Url.default_port(scheme.to_slice)
    end

    # A host as the gates compare it: lowercased, one or more trailing root dots dropped, an IPv4
    # address in any spelling the resolver accepts as its dotted quad (`IpFold`, brackets and all
    # for a mapped `[::ffff:a.b.c.d]`), and an internationalized name in its ASCII (punycode)
    # form, which is what a client puts in SNI and `Host`. Any other bracketed IPv6 literal keeps
    # its brackets around the one text of its address (`[0:0:0:0:0:0:0:1]` is `[::1]`).
    def self.host(host : String) : String
      h = host.downcase
      bracketed = h.starts_with?('[') && h.ends_with?(']')
      h = h.rstrip('.') unless bracketed
      bare = bracketed ? h[1...-1] : h
      ip = IpFold.fold(bare)
      return bracketed && ip.includes?(':') ? "[#{ip}]" : ip unless ip == bare
      ascii(h)
    end

    # `host` in ASCII form, or `host` itself when it already is (or cannot be encoded).
    def self.ascii(host : String) : String
      return host if host.ascii_only?
      URI::Punycode.to_ascii(host)
    rescue
      host
    end

    # RFC 3986 §6.2.2 normalization of a path, plus the three folds origins commonly apply on top:
    # `\` as `/` (IIS), a `;param` dropped from every segment (Tomcat, so `..;` is `..`), and
    # empty segments (`//`) collapsed. Unreserved percent-escapes are decoded first, so `%2e%2e`
    # takes part in the dot-segment removal.
    def self.path(path : String) : String
      resolve_path(path, true)[0]
    end

    # The path resolved, and how many dot segments it held. A segment is a dot segment when, with
    # its unreserved escapes decoded and its `;param` dropped, it is `.` or `..` — the same test
    # whether or not `fold` rewrites the segments that survive.
    private def self.resolve_path(path : String, fold : Bool) : {String, Int32}
      segments = [] of String
      dots = 0
      raw = path.split(SEPARATOR)
      last_kind = ""
      raw.each_with_index do |seg, i|
        next if i == 0 && seg.empty? # the leading slash
        folded = decode_unreserved(seg).split(';', 2).first
        last_kind = folded
        case folded
        when ""  then next
        when "." then dots += 1
        when ".."
          dots += 1
          segments.pop?
        else segments << (fold ? folded : seg)
        end
      end
      # A path that ended on a slash, `.` or `..` names a directory, and keeps saying so.
      trailing = raw.size > 1 && last_kind.in?("", ".", "..")
      built = String.build do |io|
        io << '/'
        segments.join(io, "/")
        io << '/' if trailing && !segments.empty?
      end
      {built, dots}
    end

    SEPARATOR = /[\/\\]/

    UNRESERVED_ESCAPE = /%(2[dDeE]|5[fF]|7[eE]|3[0-9]|[46][1-9a-fA-F]|[57][0-9aA])/

    private def self.decode_unreserved(segment : String) : String
      return segment unless segment.includes?('%')
      segment.gsub(UNRESERVED_ESCAPE, &.[1..].to_i(16).chr.to_s)
    end

    # Every `%XX` decoded, `DECODE_ROUNDS` times (fewer when a round changes nothing). Invalid
    # UTF-8 the decoding produces is scrubbed: this string is only ever compared.
    private def self.full_decode(path : String) : String
      DECODE_ROUNDS.times do
        break unless path.includes?('%')
        decoded = URI.decode(path).scrub
        break if decoded == path
        path = decoded
      end
      path
    end
  end
end
