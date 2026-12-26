require "./ascii_bytes"
require "./discover/url"
require "./flow_source"
require "./page_routes/route"
require "./proxy/codec/http1"
require "./scope"
require "./sitemap"
require "./static_asset"
require "./url"

module Gori
  # Pages a client was ON that no captured request fetched: a single-page app's own navigation.
  # `history.pushState` changes the address bar and sends nothing, so the Sitemap, which is built
  # from requests, showed such an app as one document and its API. Two sources bring them back:
  #
  #   * `Referer`: the next request the page makes on its own origin names the page it came from.
  #     It needs no request of gori's and no script in the page, and it works on traffic captured
  #     before this existed. It misses a page that asked for nothing, a hash route (a Referer has
  #     no fragment), and a site whose `Referrer-Policy` hides the path.
  #   * the DOM hooks: while the operator has them on, a hooked page reports every address it
  #     shows (`Dom::Script`), those three included.
  #
  # A route is a derived row and never a flow, like a JavaScript reference (`JsRefs`): it has no
  # method, no count takes it in, and History, QL and the exports never meet it.
  module PageRoutes
    extend self

    # The tools whose flows say where a CLIENT was. A Repeater or Fuzzer request carries the
    # Referer somebody typed or a payload replaced, and no browser was ever on that page.
    CLIENT_SOURCES = FlowSource::Kind.values.reject(&.sent_by_gori?)

    # A stylesheet is the referrer of the fonts and images it loads, and a worker script that of
    # its own requests. Neither is a page.
    NOT_PAGES = StaticAsset::MEDIA_EXT | Set{"css", "js", "mjs"}

    private REFERER = "referer".to_slice

    # The Referer value in a request head, without its query and fragment, or nil. Two values
    # that differ only in a query are one page, and the caller remembers what each one was.
    def referer(head : Bytes) : String?
      AsciiBytes.each_head_field(head) do |na, nz, va, vz|
        next unless AsciiBytes.range_eq_ci?(head, na, nz, REFERER)
        value = head[va, vz - va]
        cut = value.index { |b| b == '?'.ord || b == '#'.ord } || value.size
        return cut == 0 ? nil : String.new(value[0, cut])
      end
      nil
    end

    # The page `referer` names, or nil for one that is no page of its own: a bare origin (all a
    # cross-origin request carries by default), a stylesheet or script, or bytes no browser sends.
    # The path is kept as the client spelled it, so it meets the captured request for that page.
    def resolve(referer : String) : Key?
      return nil unless Url.absolute_form?(referer) && referer.valid_encoding?
      return nil unless Proxy::Codec::Http1.request_token_safe?(referer)
      origin = Discover::Url.parse(referer) || return nil
      path = Sitemap.node_path(Url.origin_path(referer))
      return nil if !page?(path) || StaticAsset.extension(path).try { |ext| NOT_PAGES.includes?(ext) }
      # A flow stores an IPv6 literal bare.
      host = origin.host.starts_with?('[') ? origin.host[1...-1] : origin.host
      {origin.scheme, host, origin.port, path}
    end

    # The page a hooked page says it shows at `address` (a path, with a hash route when it has one):
    # {node path, address without a query}. nil for the origin's root and for anything no address
    # bar holds. The text is page-authored, so nothing in it is taken on trust.
    #
    # A fragment is a route only when it reads as a path (`#/orders`, `#!/orders`). Any other is a
    # place on the page, or an OAuth answer such as `#access_token=…`.
    def reported(address : String) : {String, String}?
      return nil unless address.starts_with?('/') && address.valid_encoding?
      return nil unless Proxy::Codec::Http1.request_token_safe?(address)
      path, _, fragment = address.partition('#')
      path = path.partition('?')[0]
      node = Sitemap.node_path(path)
      if route = hash_route(fragment)
        node = Sitemap.node_path("#{node.rstrip('/')}/##{route}")
        path = "#{path}##{route}"
      end
      {node, path} if page?(node)
    end

    # The route in a fragment, without the parameters it carries, or nil when it is none.
    #
    # An OAuth answer comes back in the fragment, and a hash router rewrites it to
    # `#/access_token=…` or finds it behind its own callback route. So a route ends at a query, at a
    # second fragment and at a `&` that starts a parameter, it loses its `;name=value`, and one that
    # still gives a value to a name is no route. The padding of a base64 id gives none, but no
    # router's first segment is an id: `#/state=` is what is left of an answer.
    private def hash_route(fragment : String) : String?
      route = fragment.partition(/[?#]|%3f|%23/i)[0]
      if (amp = route.index('&')) && (eq = route.rindex('=')) && eq > amp
        route = route[0, amp]
      end
      route = route.gsub(/;[^\/=]*=[^\/]*/, "").rstrip('/')
      route if route.matches?(/\A!?\/./) && !route.matches?(/\A!?\/[^\/]*(?:=|%3d)|(?:=|%3d)(?!=|%3d|\/|$)/i)
    end

    # Whether a node path is a page of its own. The root is every application's document. One cut
    # at `Sitemap::MAX_DEPTH` is only the start of an address, and would be asked about as if it
    # were the whole.
    private def page?(node : String) : Bool
      node != "/" && node.count('/') < Sitemap::MAX_DEPTH
    end

    # The path a hash route's document has, or `path` itself: what a crawl or a scope rule can be
    # about, since no request ever carries the rest.
    def request_path(path : String) : String
      (cut = path.index("/#")) ? path[0, cut] : path
    end

    # A node path under a document's hash routes as the address bar has it: `/app/#/orders` is
    # `/app#/orders`.
    def address(path : String) : String
      cut = path.index("/#") || return path
      cut == 0 ? path : "#{path[0, cut]}#{path[cut + 1..]}"
    end

    # Whether one of `routes` is the page at `host` + `path`, on any origin of the host: a path tag
    # is keyed on the two.
    def at?(routes : Array(Route), host : String, path : String) : Bool
      routes.any? { |r| r.path == path && r.host.compare(host, case_insensitive: true).zero? }
    end

    # Draw the routes on a built Sitemap tree, for the TUI and the CLI alike. With `lens` on, only
    # the ones in scope: a route is not a flow, so the SQL lens the tree came through never saw it.
    # A rule never sees a fragment, which no request carries.
    # The callers draw none under a `/` query, for the reason `JsRefs.attach!` gives.
    def attach!(hosts : Array(Sitemap::Node), routes : Array(Route), scope : Scope?, *, lens : Bool) : Nil
      if lens && scope
        routes = routes.select { |r| scope.lens_shows?(r.scheme, r.host, r.port, r.address.partition('#')[0]) }
      end
      Sitemap.attach_page_routes!(hosts, routes)
    end
  end
end
