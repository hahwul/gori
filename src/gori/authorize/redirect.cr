require "uri"

module Gori
  module Authorize
    # Where a `Location` leads, compared as destinations rather than as strings.
    module Redirect
      # The value as a URL, or nil when it is not one.
      def self.parse(location : String?) : URI?
        location.try { |value| URI.parse(value) }
      rescue URI::Error | ArgumentError | OverflowError
        nil
      end

      # `location` read against the URL that answered with it.
      def self.resolve(url : String?, location : String?) : URI?
        to = parse(location)
        base = parse(url)
        to && base ? base.resolve(to) : to
      rescue URI::Error | ArgumentError | OverflowError
        nil
      end

      # Scheme, host, port and path the same, whatever the query. Paths are compared as written:
      # `/login` and `/login/` are two paths to an origin.
      def self.same_destination?(a : URI, b : URI) : Bool
        same_origin?(a, b) && a.path == b.path
      end

      # The same place, query included.
      def self.same?(a : URI, b : URI) : Bool
        same_destination?(a, b) && a.query == b.query && a.fragment == b.fragment
      end

      # Two paths that differ only where each holds an id: a fresh flow token, or a record each
      # caller got one of (`/orders/125` and `/orders/126`).
      def self.same_but_for_ids?(a : URI, b : URI) : Bool
        return false unless same_origin?(a, b)
        left, right = a.path.split('/'), b.path.split('/')
        return false unless left.size == right.size
        left.each_with_index.all? do |(seg, i)|
          seg == right[i] || (Authorize.id_like?(seg) && Authorize.id_like?(right[i]))
        end
      end

      # Does `landing` lead back to `url`, give or take the scheme, a `www.` and a trailing slash?
      # The query has to match: `/index.php?action=login` is not `/index.php`.
      def self.same_page?(url : String?, landing : URI?) : Bool
        from = parse(url)
        return false unless from && landing
        return false unless bare_host(from) == bare_host(landing) && from.query.presence == landing.query.presence
        return false unless from.path.rchop('/') == landing.path.rchop('/')
        from.scheme != landing.scheme || port(from) == port(landing)
      end

      private def self.same_origin?(a : URI, b : URI) : Bool
        a.scheme == b.scheme && a.host == b.host && port(a) == port(b)
      end

      private def self.port(uri : URI) : Int32?
        uri.port || URI.default_port(uri.scheme || "")
      end

      private def self.bare_host(uri : URI) : String?
        uri.host.try(&.downcase.lchop("www."))
      end
    end
  end
end
