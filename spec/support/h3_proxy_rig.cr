{% skip_file if flag?(:without_http3) %}

require "./h3_origin"
require "../../src/gori/proxy/quic/client"
require "file_utils"

# gori's QUIC interception, end to end, for the specs that mirror its three files
# (`proxy/h3_server`, `proxy/h3/relay`, `proxy/h3/exchange`): a real QUIC client, gori as a
# transparent listener with its UDP half up, and a real HTTP/3 origin behind it. Nothing
# below the streams is faked.
module H3ProxyRig
  alias Proxy = Gori::Proxy
  alias H3 = Gori::Proxy::H3
  alias Quic = Gori::Proxy::Quic
  alias Field = Gori::Proxy::H3::Qpack::Field

  SNI  = "localhost"
  WAIT = 5.seconds

  class Sink < Proxy::FlowSink
    getter requests = [] of Gori::Store::CapturedRequest
    getter responses = [] of Gori::Store::CapturedResponse
    getter ws = [] of NamedTuple(flow_id: Int64, direction: String, opcode: Int32, payload: Bytes)
    getter done = Channel(Nil).new(64)

    @next_id = 0_i64

    def on_request(req : Gori::Store::CapturedRequest) : Int64
      @requests << req
      @next_id += 1
    end

    def on_response(resp : Gori::Store::CapturedResponse) : Nil
      @responses << resp
      @done.send(nil)
    end

    def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                      shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
      @ws << {flow_id: flow_id, direction: direction, opcode: opcode, payload: payload.dup}
    end

    # The frame log: each connection opened, and each frame recorded on one.
    getter frame_conns = [] of {Int64, String, Int32, String}
    getter frames = [] of NamedTuple(conn: Int64, direction: String, type: UInt64, stream: Int64, size: Int32)

    def on_h2_open(host : String, port : Int32, alpn : String) : Int64
      id = @frame_conns.size.to_i64 + 1
      @frame_conns << {id, host, port, alpn}
      id
    end

    def on_h3_frame(conn_id : Int64, direction : String, type : UInt64, stream_id : Int64,
                    payload : Bytes) : Nil
      @frames << {conn: conn_id, direction: direction, type: type, stream: stream_id, size: payload.size}
    end

    getter live = [] of String
    getter live_seen = Channel(Nil).new(64)

    def on_live_body(flow_id : Int64, off : Int64, bytes : Bytes, head : Gori::Store::CapturedResponse?,
                     first : Int32, times : Bytes) : Bool
      @live << String.new(bytes)
      @live_seen.send(nil)
      true
    end

    # Wait for `count` responses to have been recorded.
    def await(count : Int32 = 1) : Nil
      count.times do
        select
        when @done.receive
        when timeout(WAIT)
          raise "no flow was recorded within #{WAIT.total_seconds}s (#{@responses.size} so far)"
        end
      end
    end
  end

  # What a client saw of one exchange.
  record Answer, status : String?, fields : Array({String, String}), body : String,
    trailers : Array({String, String})?, block : Bytes do
    def [](name : String) : String?
      fields.find { |(n, _)| n == name }.try(&.[1])
    end
  end

  # gori as a TRANSPARENT listener with its QUIC half up, in front of a real HTTP/3 origin: the
  # client dials gori's UDP port with the origin's name as SNI, exactly as a redirected one does.
  class Rig
    getter origin : H3Origin
    getter sink = Sink.new
    getter server : Proxy::Server
    getter dir : String
    getter ca : Proxy::Tls::CertAuthority

    def initialize(@origin : H3Origin, rules : Gori::Rules? = nil, interceptor : Gori::Interceptor? = nil,
                   bindings : Gori::Bindings? = nil, target_port : Int32? = nil)
      @dir = File.tempname("gori-h3-ca")
      Dir.mkdir_p(@dir)
      @ca = Proxy::Tls::CertAuthority.load_or_create(@dir)
      tunnel = Proxy::Tls::Tunnel.new(@ca, verify_upstream: false, rewriter: rules, interceptor: interceptor,
        extractor: bindings)
      @server = Proxy::Server.new("127.0.0.1", 0, @sink, tls: tunnel, rewriter: rules, interceptor: interceptor,
        transparent: true, target_port: target_port || @origin.port, extractor: bindings, http3: true)
      @server.start
    end

    def close : Nil
      @server.stop
      FileUtils.rm_rf(@dir)
    end

    # A QUIC connection to gori that trusts gori's CA and nothing else.
    def dial(sni : String? = SNI, config : H3::Config = H3::Config.new, port : Int32 = @server.port) : H3::Conn
      context = OpenSSL::SSL::Context::Client.new
      context.alpn_protocol = "h3"
      LibCrypto.x509_store_add_cert(LibSSL.ssl_ctx_get_cert_store(context), @ca.cert.handle)
      address = Socket::IPAddress.new("127.0.0.1", port)
      quic = Quic::Client.connect(address, context, sni: sni, verify_host: sni, timeout: WAIT)
      conn = H3::Conn.new(quic, server: false, config: config)
      conn.start
      conn
    end
  end

  # A NAT in front of the client: datagrams to `port` go on to gori from a source address this
  # can change mid-connection, which is what a rebinding NAT or a client changing network does.
  class Nat
    getter port : Int32

    @front : UDPSocket
    @backs = [] of UDPSocket
    @client : Socket::IPAddress?
    @closed = false

    def initialize(@target : Socket::IPAddress)
      @front = UDPSocket.new
      @front.bind("127.0.0.1", 0)
      @port = @front.local_address.port
      @backs << open_back
      spawn { outbound }
    end

    # From now on gori sees this client at a new port.
    def rebind : Nil
      @backs << open_back
    end

    # The source ports gori has been sent datagrams from.
    def source_ports : Array(Int32)
      @backs.map(&.local_address.port)
    end

    def close : Nil
      @closed = true
      @front.close
      @backs.each(&.close)
    end

    private def open_back : UDPSocket
      back = UDPSocket.new
      back.bind("127.0.0.1", 0)
      spawn { inbound(back) }
      back
    end

    private def outbound : Nil
      buffer = Bytes.new(65_536)
      until @closed
        size, from = @front.receive(buffer)
        @client = from
        @backs.last.send(buffer[0, size], @target)
      end
    rescue IO::Error
    end

    private def inbound(back : UDPSocket) : Nil
      buffer = Bytes.new(65_536)
      until @closed
        size, _ = back.receive(buffer)
        @client.try { |client| @front.send(buffer[0, size], client) }
      end
    rescue IO::Error
    end
  end

  def self.with_rig(origin_host : String = SNI, rules : Gori::Rules? = nil,
                    interceptor : Gori::Interceptor? = nil, bindings : Gori::Bindings? = nil,
                    origin_config : H3::Config = H3::Config.new, &)
    H3Origin.open(origin_host, origin_config) do |origin|
      rig = Rig.new(origin, rules, interceptor, bindings)
      begin
        yield rig, origin
      ensure
        rig.close
      end
    end
  end

  # A project's rules, interceptor and scope over a throwaway store.
  def self.with_project(&)
    with_store do |store|
      scope = Gori::Scope.load(store)
      yield Gori::Rules.load(store), Gori::Interceptor.new(scope), scope, store
    end
  end

  def self.get(path : String, authority : String? = nil, method : String = "GET") : Array(Field)
    [Field.new(":method", method), Field.new(":scheme", "https"),
     Field.new(":authority", authority || SNI), Field.new(":path", path)]
  end

  # Send one request and read its whole answer.
  def self.exchange(conn : H3::Conn, fields : Array(Field), body : String? = nil) : Answer
    stream = conn.open_request(WAIT)
    stream.read_timeout = WAIT
    stream.write_headers(fields)
    stream.write_data(body.to_slice) if body
    stream.finish
    read_answer(stream)
  end

  def self.read_answer(stream : H3::RequestStream) : Answer
    head = nil.as(H3::Headers?)
    trailers = nil.as(Array({String, String})?)
    body = IO::Memory.new
    while event = stream.read_event
      case event
      when H3::Headers
        if head.nil? || interim?(head)
          head = event
        else
          trailers = event.fields.map(&.to_tuple)
        end
      when H3::Data
        body.write(event.bytes)
      end
    end
    fields = head.try(&.fields.map(&.to_tuple)) || [] of {String, String}
    Answer.new(fields.find { |(n, _)| n == ":status" }.try(&.[1]), fields, body.to_s, trailers,
      head.try(&.block) || Bytes.empty)
  end

  private def self.interim?(head : H3::Headers) : Bool
    status = head.fields.find { |f| f.name == ":status" }.try(&.value.to_i?)
    !status.nil? && status < 200
  end

  def self.head_text(bytes : Bytes?) : String
    String.new(bytes || Bytes.empty)
  end

  # The first message held at Intercept, once there is one.
  def self.await_held(ic : Gori::Interceptor) : Gori::Interceptor::Item
    deadline = Time.instant + WAIT
    loop do
      if item = ic.pending.first?
        return item
      end
      raise "nothing was held within #{WAIT.total_seconds}s" if Time.instant > deadline
      sleep 10.milliseconds
    end
  end

  # Whether every connection the origin accepted has ended.
  def self.origin_idle?(origin : H3Origin) : Bool
    origin.@conns.all?(&.dead?)
  end
end
