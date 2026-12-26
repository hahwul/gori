require "./ascii_bytes"
require "./discover/url"
require "./flow_source"
require "./page_routes/route"
require "./proxy/codec/http1"
require "./ql"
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

    # What a query can ask of a page: its address, and whether that is in scope. Every other field
    # is about an exchange, and nobody had one with a page no request fetched.
    QUERY_FIELDS = %w[host port path url scheme scope]

    # A query a page can answer, compiled for `Store#page_routes`. `scope` is set when a `scope:`
    # term asks for it.
    record Filter, ql : QL::Filter, scope : Scope? do
      def all? : Bool
        ql == QL::EMPTY
      end
    end

    # `query` for the pages, or nil when one of its terms asks what no page can answer. All of them
    # are left out then: `-status:404` is no more true of a page than `status:404` is.
    #
    # A `scope:` term reads a column `Store#page_routes` fills in, not the SQL lens, which would
    # judge a hash route on its fragment.
    def filter(query : String, scope : Scope?) : Filter?
      return nil unless unanswered(query).empty?
      lens = scope.try { |s| QL::ScopeLens.new(s.configured? ? QL::Filter.new("in_scope", [] of DB::Any) : nil) }
      Filter.new(QL.parse(query, scope: lens), QL.uses_scope?(query) ? scope : nil)
    end

    # Why `filter` answered nil, for a surface that says so.
    def unanswered_note(query : String) : String
      "nobody requested these pages, so they have no #{unanswered(query).join(" or ")} to match; " \
      "narrow them with host:, port:, path:, url:, scheme:, scope: or plain text"
    end

    # Asked of the terms that compile: one QL drops, such as `status:>=foo`, narrows no request
    # either, and the surfaces name it as ignored.
    private def unanswered(query : String) : Array(String)
      QL.analyze(query, scope: QL::SCOPE_SHAPE_ONLY).applied.flat_map { |term| QL.fields_used(term) }.map(&.name).uniq!
        .select { |name| QL.known_field?(name) && !QUERY_FIELDS.includes?(QL.canonical_field(name)) }
    end

    # Pages to draw on a tree. The rest is empty unless a query picked them, and says what it left
    # out: `roots`, the origins that would be drawn without it, and `reached`, which of the paths on
    # the way to these pages captured requests have. `capped` as `Store#page_routes` answers it, and
    # `unseen` as `Store#unseen_screens` does.
    record Picked, routes : Array(Route), roots : Array(Sitemap::Origin) = [] of Sitemap::Origin,
      reached : Set(Key) = Set(Key).new, capped : Bool = false,
      unseen : Set({String, String, Int32}) = Set({String, String, Int32}).new

    # The pages `filter` matches, for the tree built from `entries`. `lens` is the filter those were
    # read through without the query, and `untested` what then dropped the tested ones: a query may
    # not bring back a host either of them hides.
    #
    # `cut` says the read of `entries` stopped at its limit. An origin it did not get to can have a
    # request that matches, so no root is added, as none is without a query.
    #
    # `scope` is given while the scope lens is on: a route is not a flow, so the SQL of the lens never
    # saw it.
    #
    # The tree asks at every poll while traffic comes in, so this looks up only what it needs and
    # never reads an origin whole. The scope goes first, for an origin outside it has no endpoint
    # the lens leaves, and it takes every flow there to say so.
    def pick(store : Store, filter : Filter, entries : Array(Store::SitemapOriginEntry), lens : QL::Filter, *,
             cut : Bool, scope : Scope? = nil, untested : Sitemap::Coverage? = nil, control : Store::QueryControl? = nil,
             raise_on_error : Bool = false) : Picked
      routes, capped = store.page_routes(control, filter: filter, raise_on_error: raise_on_error)
      routes = routes.select { |r| scope.lens_shows?(r.scheme, r.host, r.port, r.request_address) } if scope
      unseen = store.unseen_screens(control)
      return Picked.new(routes, capped: capped, unseen: unseen) if filter.all? || routes.empty?
      drawn = entries.map { |e| {e.scheme, e.host.downcase, e.port} }.to_set
      missing = routes.map(&.origin).uniq!.reject { |o| drawn.includes?(o) }
      roots = cut ? [] of Sitemap::Origin : store.origins_drawn(missing, lens, untested, control)
      roots.each { |o| drawn << o.key }
      routes = routes.select { |r| drawn.includes?(r.origin) }
      Picked.new(routes, roots, store.captured_paths(routes.flat_map { |r| way_to(r) }.uniq!, control), capped, unseen)
    rescue ex
      # As the reads above: the live tree goes without the pages, the one-shot CLI says it failed.
      raise ex if raise_on_error || ex.is_a?(Store::QueryCancelled)
      ::Log.warn { "page routes not read: #{ex.message}" }
      Picked.new([] of Route)
    end

    # The node paths from the root down to `route`, itself included. A hash route stops at its
    # document: no request is sent for what is below.
    private def way_to(route : Route) : Array(Key)
      path = route.path.partition("/#")[0]
      keys = [] of Key
      at = 0
      while at = path.byte_index('/'.ord, at + 1)
        keys << {*route.origin, path.byte_slice(0, at)}
      end
      keys << {*route.origin, path} unless path.empty?
      keys
    end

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
      key = named(referer) || return nil
      path = key[3]
      return nil if !page?(path) || StaticAsset.extension(path).try { |ext| NOT_PAGES.includes?(ext) }
      key
    end

    # The origin of the page `referer` names, or nil when it names more. A browser tells another
    # origin no more than this by default.
    def origin_only(referer : String) : {String, String, Int32}?
      key = named(referer)
      {key[0], key[1], key[2]} if key && key[3] == "/"
    end

    # Data calls to another origin, for each page the origin itself answered, that make an
    # application of it. Whoever loads a few numbers from elsewhere into every page has fewer.
    CALLS_PER_PAGE = 5
    # Pages at this many addresses are the screens themselves. An application is opened at one, and
    # at another one or two when it signs somebody in or is reloaded.
    SERVED_PAGES = 4

    # Whether an origin is an application whose screens go unnamed: it answered `pages` at `paths`
    # different addresses, and they read data from another origin `calls` times.
    def unseen?(pages : Int32, paths : Int32, calls : Int32) : Bool
      pages > 0 && paths < SERVED_PAGES && calls >= pages * CALLS_PER_PAGE
    end

    # Why `origins` have no routes, for the surfaces that write sentences. nil for none.
    def unseen_note(origins : Array(Sitemap::Origin)) : String?
      return nil if origins.empty?
      named = origins.first(3).map(&.label).join(", ")
      named += " and #{origins.size - 3} more" if origins.size > 3
      "no screens are listed for #{named}: the API is on another origin, and a request there names no page"
    end

    private def named(referer : String) : Key?
      return nil unless Url.absolute_form?(referer) && referer.valid_encoding?
      return nil unless Proxy::Codec::Http1.request_token_safe?(referer)
      origin = Discover::Url.parse(referer) || return nil
      # A flow stores an IPv6 literal bare.
      host = origin.host.starts_with?('[') ? origin.host[1...-1] : origin.host
      {origin.scheme, host, origin.port, Sitemap.node_path(Url.origin_path(referer))}
    end

    # The page a hooked page says it shows at `address` (a path, with a hash route when it has one):
    # {node path, address without a query}. nil for the origin's root and for anything no address
    # bar holds. The text is page-authored, so nothing in it is taken on trust.
    #
    # A fragment is a route only when it reads as a path (`#/orders`, `#!/orders`, `#users/5`). Any
    # other is a place on the page, or an OAuth answer such as `#access_token=…`.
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
      return bare_route(route.rstrip('/')) unless route.matches?(/\A!?\//)
      route = route.gsub(/;[^\/=]*=[^\/]*/, "").rstrip('/')
      route if route.matches?(/\A!?\/./) && !route.matches?(/\A!?\/[^\/]*(?:=|%3d)|(?:=|%3d)(?!=|%3d|\/|$)/i)
    end

    # `users/5`, as Backbone and Ext JS write a route. Without the slash in front there is less to
    # tell it by, so it has to start with a name and hold no `=` at all. That leaves out a URL, an
    # answer to a sign-in, and the `#12/37.56/126.97` of a map, which is another one at each move.
    # One word is a place on the page. So is `Input/output` where the page has an element of that
    # name, which only the page can tell (`Dom::Script`).
    private def bare_route(route : String) : String?
      route if route.matches?(/\A!?[A-Za-z][A-Za-z0-9_.~-]*\/./) && !route.matches?(/=|%3d/i)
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

    # Draw the routes on a built Sitemap tree, for the TUI and the CLI alike.
    def attach!(hosts : Array(Sitemap::Node), picked : Picked) : Nil
      Sitemap.attach_page_routes!(hosts, picked.routes, picked.roots, picked.reached)
    end
  end
end
