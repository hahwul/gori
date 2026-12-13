# Measure the complete footer path in a real, isolated session. No live terminal,
# sockets or network traffic are needed. Compare identical builds on the same host.
# crystal run --release bench/footer_bench.cr -- 100
# Arguments: frames per batch and optional History row count. Reports medians
# of five batches after warm-up. The marked scenario selects the loaded page.
require "file_utils"
home = File.tempname("gori-footer-bench")
ENV["GORI_HOME"] = home
require "../src/gori"
require "../spec/support/memory_backend"
require "../spec/support/history_search"

include Gori::Tui

private class FooterTerminal < Termisu
  def size : {Int32, Int32}
    {120, 24}
  end

  def title=(title : String) : Nil
  end
end

private class FooterBench < Runner
  def scenarios(&)
    Chrome::TABS.each do |tab, _|
      focus_tab(tab, :body)
      raise "could not focus #{tab}" unless @active_tab == tab
      settle_history(history_controller, @session.store) if tab == :history
      yield tab.to_s
    end
    focus_tab(:history, :body)
    settle_history(history_controller, @session.store)
    view = history_controller.view
    raise "empty history" unless view.selected_id
    view.toggle_follow if view.follow?
    yield "paused"
    view.mark_all
    STDERR.puts "History marks: #{view.mark_count}"
    yield "marked"
    view.clear_marks
    focus_tab(:repeater, :body)
    repeater_controller.repeater_new
    request = repeater_controller.current_view || raise "missing Repeater view"
    request.focus_pane(:request)
    yield "request"
    repeater_controller.editor_enter_insert
    yield "insert"
    focus_tab(:fuzzer, :body)
    fuzzer_controller.fuzz_new
    fuzzer = fuzzer_controller.current_view || raise "missing Fuzzer view"
    fuzzer.focus_pane(:config)
    yield "config"
    focus_tab(:notes, :subtabs)
    yield "strip"
    focus_tab(:history, :menu)
    yield "tabs"
  end

  def measure(name : String, width : Int32, frames : Int32) : Nil
    screen = Screen.new(MemoryBackend.new(width, 1))
    rect = Rect.new(0, 0, width, 1)
    companion = Mascot::Frame.new
    run = -> {
      Chrome.render_status(screen, rect, focus: focus_label, hints: key_hints,
        companion: companion, resource: "CPU 1%", time: "01:23 PM")
    }
    10.times { run.call }
    times = [] of Float64
    bytes = [] of UInt64
    5.times do
      allocated = GC.stats.total_bytes
      start = Time.instant
      frames.times { run.call }
      times << (Time.instant - start).total_microseconds / frames
      bytes << (GC.stats.total_bytes - allocated) // frames
    end
    puts "#{name},#{width},#{times.sort[2].round(2)},#{bytes.sort[2]}"
  end
end

private def seed_footer(store : Gori::Store, rows : Int32) : Nil
  sample = Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "sample.test", port: 80,
    method: "GET", target: "/", http_version: "HTTP/1.1",
    head: "GET / HTTP/1.1\r\nHost: sample.test\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(sample)
  (rows - 1).times { store.insert_flow(sample) }
  store.flush
  issue = store.insert_issue("Footer", Gori::Store::Severity::Low, "sample.test", nil)
  snapshot = Gori::Evidence.from_flow(store.get_flow(id) || raise "missing seeded flow")
  raise "could not seed evidence" unless store.freeze_evidence(issue, snapshot)[1].ok?
end

frames = ARGV[0]?.try(&.to_i) || 100
abort "frames must be positive" unless frames > 0
rows = ARGV[1]?.try(&.to_i) || 1
abort "rows must be positive" unless rows > 0
Dir.mkdir_p(home)
begin
  project = Gori::ProjectRegistry.new(home).temp("footer")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(home, "ca")), Gori::Verbs.registry, project)
  begin
    seed_footer(session.store, rows)
    bench = FooterBench.new(session, FooterTerminal.allocate)
    puts "scenario,columns,us_per_frame,bytes_per_frame"
    bench.scenarios do |name|
      {40, 80, 120}.each { |width| bench.measure(name, width, frames) }
    end
  ensure
    session.close
  end
ensure
  FileUtils.rm_rf(home)
end
