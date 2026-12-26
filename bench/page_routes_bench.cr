# Page routes (`Store#page_routes`): what the Sitemap pays for reading the `Referer` of every
# client request once, and then of the requests added since and of what hooked pages reported. The first read covers the project and
# runs on the thread that proxies, so besides its total the number that matters is the longest
# stretch it holds the scheduler for (P6): a fiber beside it measures how late it is woken.
#
# Fixture: FLOWS requests with a ~700-byte head and a 4 KiB response, naming PAGES pages.
#
# Measured on an M-series laptop, release, 50,000 flows: the first read ~45 ms with 300 pages and
# ~110 ms with 5,000, a flow added after it 1-2 ms with either. 5,000 reported pages are ~40 ms to
# take in and ~4 ms for each one after them. A query over 10,000 pages is 6-14 ms. Nobody waited
# over 7 ms.
#
# Build: crystal build bench/page_routes_bench.cr -o bin/page_routes_bench --release
# Run:   bin/page_routes_bench [flows] [pages]
require "../src/gori"

FLOWS = (ARGV[0]? || "50000").to_i
PAGES = (ARGV[1]? || "300").to_i

def add(store : Gori::Store, from : Int32, count : Int32) : Nil
  pad = "Cookie: #{"c" * 560}\r\n"
  store.@db.exec(<<-SQL, from, from + count - 1, PAGES, pad)
    WITH RECURSIVE n(i) AS (SELECT ?1 UNION ALL SELECT i + 1 FROM n WHERE i < ?2)
    INSERT INTO flows (created_at, scheme, host, port, method, target, http_version, request_head, response_head,
                       response_body, status, state, source)
    SELECT i, 'https', 'spa.test', 443, 'GET', '/api/items/' || i, 'HTTP/1.1',
           CAST('GET /api/items/' || i || ' HTTP/1.1' || char(13, 10) || 'Host: spa.test' || char(13, 10) || ?4 ||
                'Referer: https://spa.test/app/' || (i % ?3) || '?t=' || i || char(13, 10) || char(13, 10) AS BLOB),
           CAST('HTTP/1.1 200 OK' AS BLOB), zeroblob(4096), 200, 1, 'proxy' FROM n
    SQL
end

def timed(name : String, store : Gori::Store, query : String = "") : Nil
  late = 0.0
  done = false
  spawn do
    until done
      at = Time.instant
      sleep 1.millisecond
      late = Math.max(late, (Time.instant - at).total_milliseconds - 1)
    end
  end
  filter = Gori::PageRoutes.filter(query, Gori::Scope.load(store))
  Fiber.yield
  at = Time.instant
  routes = store.page_routes(Gori::Store::QueryControl.new, filter: filter, raise_on_error: true)[0]
  total = (Time.instant - at).total_milliseconds
  done = true
  sleep 3.milliseconds
  puts "#{name.ljust(28)} #{total.round(2)} ms · #{routes.size} routes · others waited up to #{late.round(2)} ms"
end

# What the tree pays under a query: the pages, and a second reading of their origins without it.
def picked(name : String, store : Gori::Store, query : String) : Nil
  control = Gori::Store::QueryControl.new
  filter = Gori::PageRoutes.filter(query, nil) || return
  at = Time.instant
  entries = store.sitemap_origin_entries(filter.ql, control: control)
  tree = (Time.instant - at).total_milliseconds
  at = Time.instant
  hosts = Gori::Sitemap.build(entries)
  pages = Gori::PageRoutes.pick(store, filter, entries, Gori::QL::EMPTY, cut: entries.size >= Gori::Store::SITEMAP_MAX, control: control)
  Gori::PageRoutes.attach!(hosts, pages)
  puts "#{name.ljust(28)} #{(Time.instant - at).total_milliseconds.round(2)} ms beside #{tree.round(2)} for the requests · #{pages.routes.size} routes"
end

path = File.tempname("page-routes-bench", ".db")
store = Gori::Store.open(path, background_index: false)
begin
  add(store, 1, FLOWS)
  timed("first read, #{FLOWS} flows", store)
  timed("nothing new", store)
  add(store, FLOWS + 1, 1)
  timed("one flow added", store)
  add(store, FLOWS + 2, 500)
  timed("500 flows added", store)
  (0...5_000).each_slice(20) { |ids| store.record_page_routes("https", "spa.test", 443, ids.map { |i| "/app#/r/#{i}" }, "/app") }
  timed("5,000 pages reported", store)
  timed("path:/r/4", store, "path:/r/4")
  timed("path~7$ OR scope:in", store, "path~7$ OR scope:in")
  store.record_page_routes("https", "spa.test", 443, ["/app#/r/new"], "/app")
  timed("one more, at the cap", store)
  picked("tree under path:/r/4", store, "path:/r/4")
  picked("tree under host:spa", store, "host:spa")
  store.@db.exec("DELETE FROM flows WHERE id = 1")
  timed("after a delete", store)
ensure
  store.close
  {path, "#{path}-wal", "#{path}-shm", path + Gori::OpenLock::SUFFIX}.each { |f| File.delete?(f) }
end
