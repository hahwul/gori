require "uri/punycode"
require "./url"

module Gori
  # The URL a scope GATE judges beside the one a request was sent with: how an origin would most
  # likely resolve it. Exclude rules are written for the resource (`https://shop.test/admin`), and
  # a client — or an agent working for one — reaches the same resource through spellings an
  # origin folds: `/app/../admin`, `/%2e%2e/admin`, `//admin`, `/admin;jsessionid=x/`,
  # `/x/..;/admin`, `\admin`, `HTTPS://User@Shop.Test.:443/admin`, an IDN host in Unicode. Judged
  # on the wire spelling alone, each walked past an exclude, or past an include for one path into
  # another (`/api/../admin` under an include for `/api/`).
  #
  # This is judgement only (P7): the request still goes out as written. The gates ask about BOTH
  # spellings and refuse when either is refused (`Scope#sandbox_blocks_request?`,
  # `Scope#excluded?`), so normalizing can only ever block more.
  module ScopeUrl
    # `url` normalized, or nil when that is `url` itself (or `url` has no authority).
    def self.normal(url : String) : String?
      return nil unless span = Url.authority_span(url)
      bytes = url.to_slice
      scheme = String.new(bytes[0, span.scheme_end]).downcase
      host = host(String.new(bytes[span.host_start, span.host_end - span.host_start]))
      port = span.port_start.try { |ps| String.new(bytes[ps, span.auth_end - ps]) }
      port = nil if port.nil? || port.empty? || port.to_i? == Url.default_port(scheme.to_slice)
      rest = String.new(bytes[span.auth_end, bytes.size - span.auth_end]).scrub
      rest = rest.split('#', 2).first
      path, sep, query = rest.partition('?')
      out = String.build do |io|
        io << scheme << "://" << host
        io << ':' << port if port
        io << path(path) << sep << query
      end
      out == url ? nil : out
    end

    # A host as the gates compare it: lowercased, one or more trailing root dots dropped, and an
    # internationalized name in its ASCII (punycode) form, which is what a client puts in SNI and
    # `Host`. A bracketed IPv6 literal keeps its brackets.
    def self.host(host : String) : String
      h = host.downcase
      bracketed = h.starts_with?('[') && h.ends_with?(']')
      h = h.rstrip('.') unless bracketed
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
      p = decode_unreserved(path.gsub('\\', '/'))
      segments = [] of String
      raw = p.split('/')
      raw.each_with_index do |seg, i|
        next if i == 0 && seg.empty? # the leading slash
        seg = seg.split(';', 2).first
        case seg
        when "", "." then next
        when ".."    then segments.pop?
        else              segments << seg
        end
      end
      # A path that ended on a slash, `.` or `..` names a directory, and keeps saying so.
      trailing = raw.size > 1 && raw.last.split(';', 2).first.in?("", ".", "..")
      String.build do |io|
        io << '/'
        io << segments.join('/')
        io << '/' if trailing && !segments.empty?
      end
    end

    UNRESERVED_ESCAPE = /%(2[dDeE]|5[fF]|7[eE]|3[0-9]|[46][1-9a-fA-F]|[57][0-9aA])/

    private def self.decode_unreserved(path : String) : String
      return path unless path.includes?('%')
      path.gsub(UNRESERVED_ESCAPE, &.[1..].to_i(16).chr.to_s)
    end
  end
end
