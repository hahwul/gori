require "../../spec_helper"

# The h2 half of `spec/proxy/conn/client_conn_sandbox_hold_spec.cr`, on the `Rig` shape of
# `spec/proxy/h2/stream_gate_spec.cr` (private to that file, so restated here).
private alias Frame = Gori::Proxy::H2::Frame
private alias HPACK = Gori::Proxy::H2::HPACK
private alias Gate = Gori::Proxy::H2::StreamGate

private class RecSink < Gori::Proxy::FlowSink
  getter requests = [] of Gori::Store::CapturedRequest
  getter responses = [] of Gori::Store::CapturedResponse
  @id = 0_i64

  def on_request(req : Gori::Store::CapturedRequest) : Int64
    @requests << req
    @id += 1
  end

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
    @responses << resp
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end

  # The raw h2 frame log — what an operator reads to diagnose a stalled connection. Every byte
  # gori puts on the wire must appear here, synthesized frames included.
  getter frames = [] of {String, UInt8, UInt32}

  def on_h2_frame(conn_id : Int64, direction : String, type : UInt8, flags : UInt8,
                  stream_id : UInt32, payload : Bytes) : Nil
    @frames << {direction, type, stream_id}
  end
end

private class Rig
  getter c2s : Gate # client → origin, writes to `upstream`
  getter s2c : Gate # origin → client, writes to `client`
  getter upstream : IO::Memory
  getter client : IO::Memory
  getter ic : Gori::Interceptor
  getter sink : RecSink
  getter assembler : Gori::Proxy::H2::Assembler
  getter enc_out : HPACK::Encoder    # stands in for the client's encoder
  getter enc_in = HPACK::Encoder.new # stands in for the origin's encoder
  getter heads_out : Gori::Proxy::H2::HeadRewrite
  getter heads_in : Gori::Proxy::H2::HeadRewrite

  # `host` is the CONNECT authority — the connection's own name, which a coalesced stream's
  # `:authority` may differ from (RFC 9113 §9.1.1). `indexing` makes the stand-in client encoder
  # insert into its dynamic table, i.e. behave like a browser rather than like gori's own
  # literal-only encoder.
  def initialize(@ic : Gori::Interceptor, host : String = "api.example.com", indexing : Bool = false,
                 port : Int32 = 443, rewriter : Gori::Proxy::HeadRewriter? = nil, scheme : String = "https")
    @sink = RecSink.new
    @upstream = IO::Memory.new
    @client = IO::Memory.new
    @enc_out = HPACK::Encoder.new(indexing: indexing)
    @assembler = Gori::Proxy::H2::Assembler.new(@sink, host, port)
    @heads_out = Gori::Proxy::H2::HeadRewrite.new("out", rewriter, @assembler, host)
    @heads_in = Gori::Proxy::H2::HeadRewrite.new("in", nil, @assembler, host)
    @c2s = Gate.new("out", @upstream, 1_i64, @sink, @assembler, host, port, @ic, @heads_out, scheme: scheme)
    @s2c = Gate.new("in", @client, 1_i64, @sink, @assembler, host, port, @ic, @heads_in, scheme: scheme)
    @c2s.peer = @s2c
    @s2c.peer = @c2s
  end

  # Frames actually written to the origin / the client so far.
  def to_origin : Array(Frame::Header)
    drain(@upstream)
  end

  def to_client : Array(Frame::Header)
    drain(@client)
  end

  private def drain(io : IO::Memory) : Array(Frame::Header)
    frames = [] of Frame::Header
    reader = IO::Memory.new(io.to_slice)
    begin
      while f = Frame.read(reader)
        frames << f
      end
    rescue
      # a partially-written trailing frame is not what any of these specs assert on
    end
    frames
  end
end

private def headers(stream : UInt32, block : Bytes, flags = Frame::END_HEADERS | Frame::END_STREAM) : Frame::Header
  Frame::Header.new(Frame::Type::Headers.value, flags, stream, block)
end

private def request(path : String, authority : String = "api.example.com") : Array({String, String})
  [{":method", "GET"}, {":scheme", "https"}, {":authority", authority}, {":path", path}]
end

private def with_ic(intercept : Bool = true, &)
  path = File.tempname("gori-h2gate", ".db")
  store = Gori::Store.open(path)
  begin
    scope = Gori::Scope.load(store)
    ic = Gori::Interceptor.new(scope)
    ic.toggle if intercept
    # The sandbox is independent of intercept, so the step-4 specs take the scope and leave
    # intercept off — the two gates are proved separately, then together.
    yield ic, scope
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

# The gate spawns a fiber per held stream; let it reach `reply.receive` (and, after a
# decision, let it run the release).
private def settle : Nil
  3.times { Fiber.yield }
end

# `:status 200`, one 4000-byte literal inserted into the dynamic table, then `n` one-byte

describe "Sandbox: a held h2 stream forwarded unedited" do
  it "control: goes out when the scope did not change" do
    with_ic do |ic, scope|
      scope.add("include", "host", "api.example.com")
      scope.enable_sandbox
      rig = Rig.new(ic)
      rig.c2s.accept(headers(1_u32, rig.enc_out.encode(request("/hello"))))
      settle
      ic.forward(ic.pending.first.id)
      settle
      rig.to_origin.map(&.frame_type).should eq([Frame::Type::Headers])
    end
  end

  it "control: the Sandbox refuses the same stream once the exclude exists" do
    with_ic(intercept: false) do |ic, scope|
      scope.add("include", "host", "api.example.com")
      scope.add("exclude", "string", "/hello")
      scope.enable_sandbox
      rig = Rig.new(ic)
      rig.c2s.accept(headers(1_u32, rig.enc_out.encode(request("/hello"))))
      rig.to_origin.should be_empty
    end
  end

  it "is refused when an exclude for it was added while it was held" do
    with_ic do |ic, scope|
      scope.add("include", "host", "api.example.com")
      scope.enable_sandbox
      rig = Rig.new(ic)
      rig.c2s.accept(headers(1_u32, rig.enc_out.encode(request("/hello"))))
      settle
      scope.add("exclude", "string", "/hello").should be_true
      ic.sandbox_blocks?("https", "api.example.com", "/hello", 443).should be_true
      ic.forward(ic.pending.first.id)
      settle
      rig.to_origin.should be_empty
    end
  end

  # A hold that fails open (`MAX_DEFERRED_BYTES`) releases without a decision, so the judgement
  # sits at the release, not at the operator's answer.
  it "is refused when the hold fails open after an exclude for it was added" do
    with_ic do |ic, scope|
      scope.add("include", "host", "api.example.com")
      scope.enable_sandbox
      rig = Rig.new(ic)
      rig.c2s.accept(headers(1_u32, rig.enc_out.encode(request("/hello")), Frame::END_HEADERS))
      settle
      scope.add("exclude", "string", "/hello").should be_true
      chunk = Bytes.new(16384, 0x41_u8)
      (Gate::MAX_DEFERRED_BYTES // 16384 + 2).times do
        rig.c2s.accept(Frame::Header.new(Frame::Type::Data.value, 0_u8, 1_u32, chunk))
      end
      settle
      ic.pending_count.should eq(0)
      rig.to_origin.select { |f| f.frame_type.in?(Frame::Type::Headers, Frame::Type::Data) }.should be_empty
    end
  end
end
