require "../url"

module Gori
  module PageRoutes
    # {scheme, host lowercased, port, node path without a query}: one page on its origin.
    alias Key = {String, String, Int32, String}

    # One page a client was on. `path` is where the Sitemap draws it. A hash route sits under its
    # document as `#/orders` does under `/app`: `/app/#/orders`.
    #
    # The evidence is `flow_id`, the newest request sent from the page, or `document`, the path of
    # the document whose hooked script reported it, or both.
    record Route, scheme : String, host : String, port : Int32, path : String,
      flow_id : Int64? = nil, document : String? = nil, spelled : String? = nil do
      # The path as the address bar had it, without a query: `/app#/orders`.
      def address : String
        spelled || path
      end

      def url : String
        Url.request_url(scheme, host, address, port)
      end

      def origin : {String, String, Int32}
        {scheme, host, port}
      end

      # What a scope rule is judged on. It never sees a fragment, which no request carries.
      def request_address : String
        address.partition('#')[0]
      end

      # What the `Referer` of a request sent from the page starts with. By `path`, whose trailing
      # slash is gone: the page may have been left with one and without.
      def referer : String
        Url.request_url(scheme, host, path, port)
      end

      # Whether the server cannot tell this page from its document.
      def hash? : Bool
        address.includes?('#')
      end
    end
  end
end
