{% skip_file if flag?(:without_http3) %}

require "../../src/gori/proxy/quic/listener"
require "../../src/gori/proxy/quic/tls"
require "../../src/gori/proxy/h3/conn"

# A loopback HTTP/3 origin for specs: a real QUIC listener on 127.0.0.1 with a throwaway CA,
# speaking through the same `Quic::Listener` and `H3::Conn` the proxy does. Nothing is mocked
# below the handler, so a spec that passes here has done a handshake, QPACK and flow control.
#
#   H3Origin.open do |origin|
#     origin.on { |request, stream| H3Origin.respond(stream, 200, {"x-seen" => request.path}, "ok") }
#     result = Gori::Repeater::H3Engine.send(bytes, scheme: "https", host: "127.0.0.1",
#       port: origin.port, verify_upstream: false, sni: "localhost")
#   end
#
# Dial it by address and name it with `sni:`: a spec that resolved `localhost` would walk
# `::1` first on some hosts and spend a share of its timeout learning nothing listens there.
#
# The handler runs once per request, in its own fiber, after the request has been read to its
# FIN. `raw` swaps that for a handler that gets the stream before anything is read.
class H3Origin
  alias H3 = Gori::Proxy::H3
  alias Quic = Gori::Proxy::Quic
  alias Field = Gori::Proxy::H3::Qpack::Field

  # One request as the origin read it. `fields` is the FIRST field section, pseudo-headers
  # included and in wire order; `trailers` any section after the body.
  record Request, fields : Array({String, String}), body : Bytes,
    trailers : Array({String, String})?, arrived : Time::Instant, connection : Int32 do
    def [](name : String) : String?
      fields.find { |(n, _)| n == name }.try(&.[1])
    end

    def method : String
      self[":method"] || ""
    end

    def path : String
      self[":path"] || ""
    end
  end

  getter port : Int32
  getter requests = [] of Request
  getter connections = 0
  # The CA that signed this origin's leaf, for a client that verifies.
  getter ca : Gori::Proxy::Tls::Cert

  @handler : Proc(Request, H3::RequestStream, Nil)
  @raw : Proc(H3::RequestStream, Nil)?
  @listener : Quic::Listener
  @conns = [] of H3::Conn

  def self.open(host : String = "localhost", config : H3::Config = H3::Config.new, &)
    origin = new(host, config)
    begin
      yield origin
    ensure
      origin.close
    end
  end

  def initialize(@host : String = "localhost", @config : H3::Config = H3::Config.new)
    @ca, ca_key = Gori::Proxy::Tls::CertBuilder.build_root("gori spec h3 CA")
    leaf, leaf_key = Gori::Proxy::Tls::CertBuilder.build_leaf(@host, @ca, ca_key)
    ca = @ca
    @handler = ->(_request : Request, stream : H3::RequestStream) { H3Origin.respond(stream, 200, body: "ok") }
    socket = UDPSocket.new
    socket.bind("127.0.0.1", 0)
    @port = socket.local_address.port
    select_certificate = ->(_name : String?, ssl : LibSSL::SSL) : Bool { Quic::Tls.install_leaf(ssl, leaf, leaf_key, ca) }
    @listener = Quic::Listener.new(socket, Quic::Tls.server_context, select_certificate: select_certificate) do |quic|
      serve(quic)
    end
    listener = @listener
    spawn { listener.run }
  end

  def on(&handler : Request, H3::RequestStream ->) : Nil
    @handler = handler
  end

  # Take the stream before anything is read from it.
  def raw(&handler : H3::RequestStream ->) : Nil
    @raw = handler
  end

  # Send GOAWAY on every live connection.
  def goaway : Nil
    @conns.each { |conn| conn.send_goaway(0_u64) rescue nil }
  end

  # Close every live connection, as an origin restarting would.
  def drop_connections : Nil
    @conns.each { |conn| conn.close rescue nil }
    @conns.clear
  end

  def close : Nil
    drop_connections
    @listener.close
  end

  # A whole response: HEADERS, optional DATA, optional trailers, FIN.
  def self.respond(stream : H3::RequestStream, status : Int32,
                   headers : Hash(String, String) | Array({String, String}) = [] of {String, String},
                   body : String | Bytes = "", trailers : Array({String, String})? = nil) : Nil
    fields = [Field.new(":status", status.to_s)]
    headers.each { |name, value| fields << Field.new(name, value) }
    stream.write_headers(fields)
    stream.write_data(body.to_slice) unless body.empty?
    trailers.try { |list| stream.write_headers(list.map { |(name, value)| Field.new(name, value) }) }
    stream.finish
  end

  private def serve(quic : Quic::Conn) : Nil
    quic.await_handshake(5.seconds)
    conn = H3::Conn.new(quic, server: true, config: @config)
    conn.start
    @conns << conn
    @connections += 1
    number = @connections
    while stream = conn.accept_request
      handle(stream, number)
    end
  rescue IO::Error
  end

  # A method, so each fiber owns its `stream`.
  private def handle(stream : H3::RequestStream, connection : Int32) : Nil
    spawn do
      if raw = @raw
        raw.call(stream)
      else
        request = read_request(stream, connection)
        @requests << request
        @handler.call(request, stream)
      end
    rescue IO::Error
    end
  end

  private def read_request(stream : H3::RequestStream, connection : Int32) : Request
    stream.read_timeout = 10.seconds
    fields = nil.as(Array({String, String})?)
    trailers = nil.as(Array({String, String})?)
    body = IO::Memory.new
    while event = stream.read_event
      case event
      when H3::Headers
        list = event.fields.map(&.to_tuple)
        fields ? (trailers = list) : (fields = list)
      when H3::Data
        body.write(event.bytes)
      end
    end
    Request.new(fields || [] of {String, String}, body.to_slice, trailers, Time.instant, connection)
  end
end
