require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"

include Gori::Tui

private alias Mode = RepeaterSendCard::Mode

private CA_ROOT = File.tempname("gori-marked-send-ca")
Spec.after_suite { FileUtils.rm_rf(CA_ROOT) }

# Answers `/s<code>` with that status and counts the connections it took, so an example can tell
# one shared connection from one each.
private class StatusOrigin
  getter port : Int32
  getter conns = 0
  getter lines = [] of String

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn do
      while c = (@server.accept? rescue nil)
        @conns += 1
        spawn_with(c) do |conn|
          while head = Gori::Proxy::Codec::Http1.read_head(conn)
            line = String.new(head).lines.first
            conn.skip(String.new(head)[/Content-Length: (\d+)/, 1]?.try(&.to_i) || 0)
            @lines << line
            code = line[/\/s(\d+)/, 1]? || "200"
            conn << "HTTP/1.1 #{code} X\r\nContent-Length: #{line.bytesize}\r\n\r\n" << line
            conn.flush
          end
        rescue
        ensure
          conn.close rescue nil
        end
      end
    end
  end

  def close : Nil
    @server.close rescue nil
  end
end

# One saved tab per request text, every one aimed at a live origin.
private def with_tabs(*requests : String, &)
  origin = StatusOrigin.new
  root = File.tempname("gori-marked-send")
  Dir.mkdir_p(root)
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(CA_ROOT), Gori::Verbs.registry,
    Gori::ProjectRegistry.new(root).temp("marked"))
  begin
    requests.each_with_index do |req, i|
      session.store.insert_repeater("http://127.0.0.1:#{origin.port}", req.to_slice, false, true, nil, i)
    end
    host = FakeHost.new(session, :repeater)
    yield RepeaterController.new(host), host, origin
  ensure
    origin.close
    session.close
    FileUtils.rm_rf(root)
  end
end

private def get(path : String) : String
  "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
end

private def mark_all(c : RepeaterController) : Nil
  c.count.times { |i| c.toggle_subtab_mark(i) }
end

# Until nothing is in flight and every answer has been applied.
private def settle(c : RepeaterController) : Nil
  deadline = Time.instant + 10.seconds
  loop do
    c.drain_results
    break unless c.any_inflight?
    raise "the sends never finished" if Time.instant > deadline
    sleep 5.milliseconds
  end
  c.drain_results
end

# Each tab's status, or the error its send ended with, so a failure here names its cause.
private def statuses(c : RepeaterController) : Array(Int32 | String | Nil)
  (0...c.count).map do |i|
    view = c.view_at(i).not_nil!
    status = view.last_http_response.try { |(head, _)| String.new(head)[9, 3].to_i }
    (status || view.@result.try(&.error)).as(Int32 | String | Nil)
  end
end

describe "RepeaterController#repeater_send with marks" do
  it "sends the tab on screen at once when nothing is marked" do
    with_tabs(get("/s200"), get("/s401")) do |c, host, origin|
      c.jump_subtab(1)
      c.repeater_send
      settle(c)
      host.send_cards.should be_empty
      host.confirms.should be_empty
      origin.lines.should eq(["GET /s401 HTTP/1.1"])
      c.subtab_labels.last.should_not contain(Chrome::CHIP_STATUS_SEP) # an unmarked tab says nothing
    end
  end

  it "asks with the card for two or more, Separately first" do
    with_tabs(get("/s200"), get("/s401")) do |c, host, origin|
      mark_all(c)
      c.repeater_send
      card = host.send_cards.last
      card.title.should eq("SEND 2 SUB-TABS")
      card.mode.should eq(Mode::Separately)
      card.rows.each(&.blocker.should(be_nil))
      origin.lines.should be_empty # asking sends nothing
    end
  end

  it "names the one marked tab when another is on screen" do
    with_tabs(get("/s200"), get("/s401")) do |c, host, origin|
      c.jump_subtab(0)
      c.toggle_subtab_mark(1)
      c.repeater_send
      settle(c)
      host.send_cards.should be_empty
      host.confirms.last[1].should contain("#2")
      origin.lines.should eq(["GET /s401 HTTP/1.1"])
    end
  end

  {Mode::Separately, Mode::OneConnection, Mode::AtOnce}.each do |mode|
    it "puts each answer in the tab that sent it, and its status on the strip (#{mode})" do
      with_tabs(get("/s200"), get("/s401"), get("/s503")) do |c, host, origin|
        mark_all(c)
        host.send_mode = mode
        c.repeater_send
        settle(c)
        statuses(c).should eq([200, 401, 503])
        c.subtab_labels.map(&.split(Chrome::CHIP_STATUS_SEP).last).should eq(%w[200 401 503])
        origin.conns.should eq(mode.one_connection? ? 1 : 3)
        host.session.store.repeaters.map { |r| String.new(r.response_head.not_nil!)[9, 3] }.should eq(%w[200 401 503])
        host.statuses.last.should eq("one connection: 3/3 answered · 1×2xx") if mode.one_connection?
        host.statuses.last.should eq("at once: 3/3 answered · 1×2xx") if mode.at_once?

        c.toggle_subtab_mark(0) # unmarked: its chip is a plain name again
        c.subtab_labels.first.should_not contain(Chrome::CHIP_STATUS_SEP)
      end
    end
  end

  it "sends one connection in strip order" do
    with_tabs(get("/s200?a"), get("/s200?b"), get("/s200?c")) do |c, host, origin|
      [2, 0, 1].each { |i| c.toggle_subtab_mark(i) }
      host.send_mode = Mode::OneConnection
      c.repeater_send
      settle(c)
      origin.lines.map(&.[/\?(\w)/, 1]).should eq(%w[a b c])
    end
  end

  it "ends a head that has no blank line, in the saved request too" do
    with_tabs("GET /s200 HTTP/1.1\r\nHost: h", get("/s201")) do |c, host, _|
      mark_all(c)
      host.send_mode = Mode::OneConnection
      c.repeater_send
      settle(c)
      statuses(c).should eq([200, 201])
      String.new(host.session.store.repeaters.first.request).should end_with("\n\n")
    end
  end

  it "remembers the mode for the same marks, and starts over when they change" do
    with_tabs(get("/s200"), get("/s201"), get("/s202")) do |c, host, _|
      c.toggle_subtab_mark(0)
      c.toggle_subtab_mark(1)
      host.send_mode = Mode::AtOnce
      c.repeater_send
      settle(c)
      host.send_mode = nil
      c.repeater_send
      host.send_cards.last.mode.should eq(Mode::AtOnce)
      c.toggle_subtab_mark(2)
      c.repeater_send
      host.send_cards.last.mode.should eq(Mode::Separately)
    end
  end

  it "says what keeps a set from going as one, naming the tab" do
    with_tabs(get("/s200"), "GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", get("/s202")) do |c, host, _|
      mark_all(c)
      c.repeater_send
      separately, one, race, timing = host.send_cards.last.rows
      separately.blocker.should be_nil
      one.blocker.to_s.should start_with("#2 has §…§ markers")
      race.blocker.should eq(one.blocker)
      timing.blocker.should eq("compares exactly 2 sub-tabs")
    end
  end

  it "names what differs between the marked tabs" do
    with_tabs(get("/s200"), get("/s201")) do |c, host, _|
      c.view_at(1).not_nil!.toggle_http2
      mark_all(c)
      c.repeater_send
      host.send_cards.last.rows[1].blocker.should eq("the sub-tabs differ in HTTP version")
    end
  end

  it "keeps one connection for HTTP/1.1, while a race may use HTTP/2" do
    with_tabs(get("/s200"), get("/s201")) do |c, host, _|
      2.times { |i| c.view_at(i).not_nil!.toggle_http2 }
      mark_all(c)
      c.repeater_send
      _, one, race, _ = host.send_cards.last.rows
      one.blocker.to_s.should start_with("HTTP/1.1 only")
      race.blocker.should be_nil
      race.detail.should contain("single-packet h2")
    end
  end
end

private OLD_GROUP = "POST /s200 HTTP/1.1\r\nHost: h\r\nContent-Length: 6\r\n\r\nb1\r\nb2\r\n%%%\r\nGET /s401 HTTP/1.1\r\nHost: h\r\n\r\n"

describe "RepeaterController with a tab saved as an old %%% group" do
  it "opens each request in a sub-tab of its own, marked, and keeps the original" do
    with_tabs(OLD_GROUP) do |c, host, origin|
      host.session.store.set_repeater_name(host.session.store.repeaters_meta.first.id, "flow")
      c.reconcile
      host.alt_answer = false # split
      c.repeater_send
      host.alt_confirms.last[1].should contain("2 requests")
      origin.lines.should be_empty
      c.count.should eq(3)
      String.new(host.session.store.repeaters.first.request).should eq(OLD_GROUP)
      c.view_at(1).not_nil!.request_text.should eq("POST /s200 HTTP/1.1\r\nHost: h\r\nContent-Length: 6\r\n\r\nb1\r\nb2")
      c.view_at(2).not_nil!.request_text.should eq(get("/s401").sub("127.0.0.1", "h"))
      c.marked_subtab_indices.should eq([1, 2])
      c.subtab_index.should eq(1)
      host.session.store.repeaters_meta.map(&.name).should eq(["flow", "flow (1)", "flow (2)"])

      host.send_mode = Mode::OneConnection
      c.repeater_send
      settle(c)
      statuses(c).should eq([nil, 200, 401])
    end
  end

  it "sends the whole pane as one request when asked to" do
    with_tabs(OLD_GROUP) do |c, host, _|
      wire = String.new(c.view_at(0).not_nil!.request_bytes)
      wire.should contain("%%%\r\nGET /s401")
      host.alt_answer = true # send as is
      c.repeater_send
      settle(c)
      c.count.should eq(1)
      statuses(c).should eq([200])
    end
  end

  it "asks to split it before it joins a marked send" do
    with_tabs(OLD_GROUP, get("/s200")) do |c, host, origin|
      mark_all(c)
      c.repeater_send
      host.send_cards.should be_empty
      host.statuses.last.should contain("#1 holds several requests")
      origin.lines.should be_empty
    end
  end

  it "refuses minimize, which would read the requests as one" do
    with_tabs(OLD_GROUP) do |c, _, _|
      c.view_at(0).not_nil!.minimize_refusal.to_s.should contain("holds 2 requests separated by %%%")
    end
  end

  # A `%%%` line the ORIGIN sent is the capture's own text: nobody authored a second request.
  it "leaves a captured body with a %%% line alone" do
    view = RepeaterView.new
    view.restore("http://h", OLD_GROUP, false, true, evidence: true)
    view.legacy_group.should be_nil
    view.minimize_refusal.should be_nil
  end
end

# The strip itself, so a separator the screen would reveal or measure wide shows up here.
private def strip(labels : Array(String), active : Int32, w = 60) : MemoryBackend
  MemoryBackend.new(w, 1).tap do |b|
    Chrome.render_tab_strip(Screen.new(b), Rect.new(0, 0, w, 1), labels, active, true, marked: Set{0, 1})
  end
end

describe "a chip that ends in a status" do
  sep = Chrome::CHIP_STATUS_SEP

  it "draws the status one blank after the name, on the active chip and the others" do
    b = strip(["1:login#{sep}200", "2:cart#{sep}401", "3:fix 404"], 0)
    b.row(0).should contain("▌1:login 200   ▌2:cart 401    3:fix 404")
    at = b.row(0).index("401").not_nil!
    b.fg_grid[0][at].should eq(Theme.status_color(401))
    b.fg_grid[0][b.row(0).index("404").not_nil!].should eq(Theme.text) # a name, not an answer
  end

  it "clips the name and keeps the tags and the status" do
    label = "1:a-very-long-sub-tab-name #auth#{sep}401"
    num, tags = Chrome.chip_zones(label)
    label[num...tags].should eq("a-very-long-sub-tab-name")
    label[tags..].should eq(" #auth#{sep}401")
  end
end
