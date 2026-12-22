require "./spec_helper"
require "socket"

# `--verbatim` / `verbatim: true` means ONE thing on every surface that offers it: the
# operator's bytes go out untouched — no `$ENV`/`$BIND`/`$GEN` expansion (and no refusal of an
# unresolved one), no bare-LF-to-CRLF promotion, no Content-Length resync or insertion, no
# header-name case change, no client hints. The audit that produced these specs found the name
# meaning two different things (the Fuzzer's `--verbatim` once stopped only the Content-Length
# resync), so this file pins the four observable axes together: a drift on any surface, or a
# new surface that reads the flag more weakly, fails here.
#
# The CL-only subset has its OWN name — `--no-update-content-length` / `update_content_length:
# false` — and the one axis that tells them apart (a `$VAR` left literal vs expanded) is pinned
# too, so the two can never collapse back into one flag.

private UNRESOLVED = "GET /x?q=$ENV.NOT_SET HTTP/1.1\r\nHost: h.test\r\n\r\n"
private DISAGREE   = "POST /x HTTP/1.1\r\nHost: h.test\r\nContent-Length: 2\r\n\r\nhello"
private BARE_LF    = "GET /x HTTP/1.1\r\nHost: h.test\nX-A: 1\r\n\r\n"

# A Fuzzer template needs one real position, so a marker header goes in right after the request
# line (every entry has one), where the asserted substrings never reach.
private def with_marker(raw : String) : String
  raw.sub("HTTP/1.1\r\n", "HTTP/1.1\r\nX-Mark: §a§\r\n")
end

# What the Repeater's verbatim plan would put on the wire (its `Sender#wire`, no socket).
private def repeater_verbatim_wire(raw : String) : String
  plan = Gori::Repeater::Plan.build(
    Gori::Repeater::PlanOptions.new([raw.to_slice],
      expand_request: false, expand_bindings: false, auto_content_length: false,
      preserve_field_case: true, target: "http://h.test"),
    ungated_outbound)
  String.new(plan.wire_bytes)
end

# The Fuzzer's verbatim baseline (its `--verbatim` / `fuzz_start{verbatim}`), marker rendered.
private def fuzz_verbatim_baseline(raw : String) : String
  opts = Gori::Fuzz::PlanOptions.new(with_marker(raw), target: "http://h.test",
    sources: [Gori::Fuzz::InlineList.new(["v"]).as(Gori::Fuzz::PayloadSource)], verbatim: true)
  String.new(Gori::Fuzz::Plan.build(opts, ungated_outbound).generator.baseline_request)
end

# The Content-Length-only baseline: `--no-update-content-length`, everything else still applied.
private def fuzz_cl_only_baseline(raw : String) : String
  opts = Gori::Fuzz::PlanOptions.new(with_marker(raw), target: "http://h.test",
    sources: [Gori::Fuzz::InlineList.new(["v"]).as(Gori::Fuzz::PayloadSource)], verbatim: false)
  opts.config.update_content_length = false
  String.new(Gori::Fuzz::Plan.build(opts, ungated_outbound).generator.baseline_request)
end

private MIXED_CASE = "GET /x HTTP/1.1\r\nHost: h.test\r\nX-Probe: 1\r\n\r\n"

# A loopback h2c origin that answers 200 and keeps each request's regular field names as they
# were on the wire. The case of a name is settled in the h2 encoder, past every text above.
private class NamesOrigin
  private alias Frame = Gori::Proxy::H2::Frame
  private alias HPACK = Gori::Proxy::H2::HPACK

  getter names = [] of Array(String)

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while conn = @server.accept?
        spawn serve(conn)
      end
    end
  end

  def url : String
    "http://127.0.0.1:#{@server.local_address.port}"
  end

  def close : Nil
    @server.close
  end

  private def serve(conn : TCPSocket) : Nil
    conn.read_timeout = 5.seconds
    Frame.read_preface(conn)
    conn.write(Frame::Header.new(Frame::Type::Settings.value, 0_u8, 0_u32, Bytes.empty).to_bytes)
    dec, enc = HPACK::Decoder.new, HPACK::Encoder.new
    while f = Frame.read(conn)
      next unless f.frame_type.try(&.headers?)
      @names << dec.decode(f.payload).map(&.[0]).reject(&.starts_with?(':'))
      conn.write(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS | Frame::END_STREAM,
        f.stream_id, enc.encode([{":status", "200"}])).to_bytes)
    end
  rescue
  ensure
    conn.close
  end
end

private def with_names_origin(&) : Nil
  origin = NamesOrigin.new
  begin
    yield origin
  ensure
    origin.close
  end
end

# Two sends of a sweep, so a pooled run covers a fresh connection and a reused one.
private def sweep_h2(url : String, verbatim : Bool, keep_alive : Bool) : Nil
  plan = Gori::Fuzz::Plan.build(Gori::Fuzz::PlanOptions.new(MIXED_CASE, target: url, http2: true,
    sources: [Gori::Fuzz::NullPayloads.new(2).as(Gori::Fuzz::PayloadSource)],
    verbatim: verbatim, verify: false,
    config: Gori::Fuzz::Config.new(concurrency: 1, keep_alive: keep_alive)), ungated_outbound)
  plan.engine.run { }
end

describe "verbatim means the same on every surface" do
  it "keeps an HTTP/2 field name's case on the wire, and only under verbatim" do
    with_names_origin do |origin|
      {true, false}.each do |verbatim|
        name = verbatim ? "X-Probe" : "x-probe"
        Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new([MIXED_CASE.to_slice], http2: true,
          preserve_field_case: verbatim, target: origin.url), ungated_outbound).send.error.should be_nil
        origin.names.should eq([[name]])
        origin.names.clear
        {true, false}.each do |keep_alive|
          sweep_h2(origin.url, verbatim, keep_alive)
          origin.names.should eq([[name], [name]])
          origin.names.clear
        end
      end
    end
  end

  # The operator's uppercase name is the probe. One the session slot adds is not, and an
  # uppercase `Authorization` would have a strict origin reset every send.
  it "adds a session slot's header in lowercase to a verbatim HTTP/2 send" do
    with_store do |store|
      slots = Gori::SessionSlots.load(store)
      slots.save([Gori::SessionSlot.new("admin", set_headers: [{"Authorization", "Bearer A"}, {"x-probe", "2"}])])
      slots.activate("admin")
      previous = Gori::Env.layer
      Gori::Env.layer = Gori::Bindings.load(store, slots)
      begin
        with_names_origin do |origin|
          plan = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new([MIXED_CASE.to_slice], http2: true,
            preserve_field_case: true, target: origin.url), ungated_outbound)
          plan.send.error.should be_nil
          sweep_h2(origin.url, verbatim: true, keep_alive: true)
          origin.names.should eq([["X-Probe", "authorization"]] * 3)
        end
        # HTTP/1.1 keeps the slot's own spelling.
        h1 = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new([MIXED_CASE.to_slice],
          preserve_field_case: true, target: "http://h.test"), ungated_outbound)
        String.new(h1.wire_bytes).should contain("\r\nAuthorization: Bearer A\r\n")
      ensure
        Gori::Env.layer = previous
      end
    end
  end

  it "minimizes and records an HTTP/2 request with the names a verbatim send puts out" do
    with_store do |store|
      with_names_origin do |origin|
        # A query parameter, so the search has something to remove.
        id = store.insert_repeater(origin.url, MIXED_CASE.sub("/x", "/x?a=1").to_slice, true, true, nil, 0)
        tools = tools_for(store)
        {true, false}.each do |verbatim|
          tools.call("minimize_repeater",
            JSON.parse({repeater_id: id, verbatim: verbatim, allow_unscoped: true}.to_json)).is_error.should be_false
          origin.names.flatten.uniq!.should eq([verbatim ? "X-Probe" : "x-probe"])
          origin.names.clear

          started = tools.call("fuzz_start", JSON.parse({url: origin.url, template: MIXED_CASE, http2: true,
                                                         payloads: [{null: 1}], verbatim: verbatim, record_history: "all", allow_unscoped: true}.to_json))
          started.is_error.should be_false
          job = JSON.parse(started.text)["job_id"].as_s
          200.times do
            status = JSON.parse(tools.call("fuzz_status", JSON.parse({job_id: job}.to_json)).text)["status"]
            break unless status.as_s == "running"
            sleep 10.milliseconds
          end
          sent = origin.names.flatten
          sent.should eq([verbatim ? "X-Probe" : "x-probe"])
          origin.names.clear
          fid = store.recent_flows(1).first.id
          String.new(store.get_flow(fid).not_nil!.request_head).should contain("\r\n#{sent[0]}: 1\r\n")
        end
      end
    end
  end

  it "leaves an unresolved $ENV literal and does not refuse the send" do
    repeater_verbatim_wire(UNRESOLVED).should contain("q=$ENV.NOT_SET")
    fuzz_verbatim_baseline(UNRESOLVED).should contain("q=$ENV.NOT_SET")
  end

  it "leaves a Content-Length that disagrees with the body" do
    repeater_verbatim_wire(DISAGREE).should contain("Content-Length: 2\r\n")
    fuzz_verbatim_baseline(DISAGREE).should contain("Content-Length: 2\r\n")
  end

  it "keeps a bare-LF header line unpromoted" do
    repeater_verbatim_wire(BARE_LF).should contain("Host: h.test\nX-A: 1")
    fuzz_verbatim_baseline(BARE_LF).should contain("Host: h.test\nX-A: 1")
  end
end

describe "the Content-Length-only switch is not verbatim" do
  # A disagreeing Content-Length stays (the CL half), but the head's bare LF is still promoted
  # to CRLF — the axis that separates it from verbatim, which keeps the LF.
  it "keeps the Content-Length but still promotes a bare-LF head" do
    raw = "POST /x HTTP/1.1\r\nHost: h.test\nContent-Length: 2\r\n\r\nhello"
    out = fuzz_cl_only_baseline(raw)
    out.should contain("Content-Length: 2\r\n")          # the CL half: untouched
    out.should contain("Host: h.test\r\nContent-Length") # the other axes: bare LF promoted
    out.should_not contain("Host: h.test\nContent-Length")
  end
end
