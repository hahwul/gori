# just docs-samples — draw the playground with the real TUI, without a TTY,
# live traffic or a user's project. Each run is [style index, text].
require "file_utils"

SAMPLE_HOME = File.tempname("gori-samples")
Dir.mkdir(SAMPLE_HOME)
ENV["GORI_HOME"] = SAMPLE_HOME
at_exit { FileUtils.rm_rf(SAMPLE_HOME) }

require "../src/gori/linux_link"
require "../src/gori"

include Gori::Tui

private module Samples
  extend self

  # Reserve enough cells for the longest built-in. The web preview substitutes
  # the current name in the response and Appearance row.
  NAME = "playground_theme"

  # Real themes can share colours across roles. Give each field its own marker
  # so changing one field in the browser never recolours another by accident.
  def palette
    markers = {} of String => String
    {% for field, i in Theme::Palette.instance_vars %}
      markers[{{ field.name.stringify }}] = "#%02x%02x%02x" % { {{ i }} * 10, ({{ i }} * 67) % 256, 128 }
    {% end %}
    Dir.mkdir(Gori::Paths.themes_dir)
    File.write(File.join(Gori::Paths.themes_dir, "#{NAME}.json"), markers.to_json)
    Theme.load_custom
    Gori::Settings.theme = NAME
    raise "Missing sample palette" unless Theme.apply(NAME)
    roles = markers.to_h { |name, hex| {Color.from_hex(hex), name} }
    roles[Theme.blend(Theme.focus_gold, Theme.panel, Chrome::SUBTAB_DIM_GOLD)] = "tab_dim"
    roles[Theme.blend(Theme.muted, Theme.panel, 0.65)] = "panel_rail"
    roles[Chrome.menu_number_ink] = "menu_number"
    roles[Theme.ink_on(Theme.focus_gold)] = "focus_ink"
    roles
  end

  class Grid < Backend
    @rows : Array(Array({String, Color, Color, Bool}))
    getter size : {Int32, Int32}

    def initialize(@size)
      @rows = Array.new(size[1]) { Array.new(size[0], {" ", Theme.text, Theme.bg, false}) }
    end

    def put(x : Int32, y : Int32, grapheme : Char | String, fg : Color, bg : Color, attr : Attribute) : Nil
      @rows[y][x] = {grapheme.to_s, fg, bg, attr.bold?}
    end

    def lines(roles, styles)
      @rows.map do |row|
        row.chunks { |_, fg, bg, bold| {roles[fg], roles[bg], bold} }.map do |style, cells|
          id = styles[style] ||= styles.size
          {id, cells.join { |cell| cell[0] }}
        end
      end
    end
  end

  def seed(store)
    # Newest first. The highlighted exchange shows markup in the request
    # and pretty JSON in the response, covering all six syntax colours.
    html = <<-HTML
      <!doctype html>
      <!-- Product card -->
      <main class="preview">
        <h1>Spring collection</h1>
        <button>Add to cart</button>
      </main>
      HTML
    count = {{ Theme::Palette.instance_vars.size }}
    preview = {preview: {format: "html", colors: count, custom: false, theme: NAME}}.to_json
    flows = [
      {"POST", "api", "/preview", 200, 39, "application/json", preview},
      {"GET", "cdn", "/assets/store.css", 200, 18, "text/css", ".card { display: grid; }"},
      {"GET", "shop", "/collections/spring", 200, 44, "text/html", html},
      {"GET", "api", "/v1/orders", 503, 86, "application/json", %({"error":"Unavailable"})},
      {"GET", "live", "/events", 200, 1240, "text/event-stream", "data: updated\n\n"},
      {"DELETE", "api", "/v1/cart/9", 204, 79, nil, ""},
      {"GET", "shop", "/search?q=green+tea", 200, 52, "text/html", html},
      {"GET", "cdn", "/favicon.ico", 404, 26, "text/plain", "Not found"},
      {"POST", "api", "/v1/cart", 201, 47, "application/json", %({"id":9,"items":1})},
      {"GET", "api", "/v1/products?limit=20", 200, 34, "application/json", %({"products":[]})},
      {"GET", "shop", "/offers", 302, 15, nil, ""},
      {"PATCH", "api", "/v1/preferences", 200, 31, "application/json", %({"saved":true})},
      {"GET", "api", "/v1/profile", 200, 29, "application/json", %({"name":"demo"})},
      {"GET", "api", "/v1/orders", 401, 32, "application/json", %({"error":"Sign in"})},
      {"GET", "shop", "/", 200, 63, "text/html", html},
    ]
    start = Time.utc(2026, 12, 17, 19, 10, 21).to_unix
    flows.reverse_each.with_index do |(method, subdomain, path, status, ms, type, body), index|
      host = "#{subdomain}.demo.test"
      request = path == "/preview" ? html : ""
      head = "#{method} #{path} HTTP/2\r\nhost: #{host}\r\naccept: #{type || "*/*"}\r\n"
      head += "content-type: text/html\r\n" unless request.empty?
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: (start + index * 7) * 1_000_000,
        scheme: "https", host: host, port: 443, method: method, target: path, http_version: "HTTP/2",
        head: (head + "\r\n").to_slice, body: request.to_slice, body_size: request.bytesize.to_i64,
        source: Gori::FlowSource::Kind::Proxy))
      response = "HTTP/2 #{status}\r\ncache-control: no-store\r\n"
      response += "content-type: #{type}\r\n" if type
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: status, content_type: type, head: (response + "\r\n").to_slice,
        body: body.to_slice, body_size: body.bytesize.to_i64, duration_us: ms * 1000_i64,
        state: Gori::Store::FlowState::Complete))
    end
    store.flush
  end

  def draw(store, registry, size, scene)
    grid = Grid.new(size)
    screen = Screen.new(grid)
    layout = Layout.compute(*size)
    Chrome.render_top_bar(screen, layout.topbar, project: "demo", listen: "localhost:8070",
      scope: "scope:off", probe: "probe:passive", asks: 1)
    Chrome.render_rule(screen, layout.rule)
    Chrome.render_menu(screen, layout.menu, active_tab: :history, focused: false,
      numbered: true, tabs: Chrome.visible_tabs([] of {String, Bool}))

    view = HistoryView.new
    view.set_registry(registry)
    view.reload(store)
    detail = scene == "detail"
    if detail
      raise "Missing sample flow" unless view.open_detail(store)
      view.pretty = true
      view.set_detail_pane_public(:response)
      BodyChrome.framed(screen, layout.body, false) { |inner| view.render_drill(screen, inner, false, true) }
    else
      focused = scene == "history"
      BodyChrome.framed(screen, layout.body, focused) { |inner| view.render_list(screen, inner, focused) }
    end

    if scene == "settings"
      settings = PreferencesOverlay.new(:theme)
      settings.render(screen, layout.body)
      hints = settings.shortcut_hints
      focus = "SETTINGS"
    else
      hints = HistoryHints.build(view, registry, nil, detail: detail)
      focus = detail ? "DETAIL" : "BODY"
    end
    Chrome.render_status(screen, layout.status, focus: focus, hints: hints, time: "07:12 PM", resource: "CPU 2% MEM 34M")
    grid
  end

  def export(store)
    roles = palette
    seed(store)
    registry = Gori::Verbs.registry
    styles = {} of {String, String, Bool} => Int32
    screens = [128, 84, 52].map do |cols|
      panes = %w[history detail settings].to_h do |scene|
        grid = draw(store, registry, {cols, 27}, scene)
        {scene, grid.lines(roles, styles)}
      end
      {cols: cols, panes: panes}
    end
    data = {name: NAME, styles: styles.keys, screens: screens}
    File.write(File.join(__DIR__, "../docs/static/data/theme-samples.json"), data.to_json + "\n")
  end
end

store = Gori::Store.open(Gori::Paths.default_db, background_index: false)
begin
  Samples.export(store)
ensure
  store.close
end
