require "socket"
require "../../src/gori/proxy/h2/frame"
require "../../src/gori/proxy/h2/hpack"

# A front end and a back end on 127.0.0.1 that each read a request's body their own way.
#
# `front` / `back`: `:cl` reads Content-Length and ignores Transfer-Encoding, `:te` reads the
# chunks, `:lenient_te` also accepts `Transfer-Encoding :`, `:none` ignores any body. `:h2` is a
# front end that takes HTTP/2 and writes HTTP/1.1 with the headers it was given, `:h2_strict` one
# that frames the HTTP/1.1 request itself.
#
# `pool`: `:shared` hands any idle back-end connection to any client, `:locked` gives each client
# connection one of its own. `front: nil` puts the client on the back end itself.
#
# `early`: the back end answers a POST 405 from its head, and reads the body after that.
# `gives_up`: how long the back end waits for a body before it answers 408.
class SmugglingLab
  private alias Frame = Gori::Proxy::H2::Frame
  private alias HPACK = Gori::Proxy::H2::HPACK

  private class BadRequest < Exception
  end

  private class BackConn
    getter io : TCPSocket
    property? dead = false

    def initialize(@io)
    end
  end

  getter port : Int32
  # The request lines the back end answered.
  getter answered = [] of String

  def initialize(@front : Symbol?, @back : Symbol, @pool : Symbol = :shared, @refuse_both = false,
                 @early = false, @gives_up : Time::Span? = nil,
                 @home : Proc(String, {Int32, String}) = ->(_target : String) { {200, "home page"} },
                 @missing : Proc(String, {Int32, String}) = ->(_target : String) { {404, "not found"} })
    @idle = [] of BackConn
    @back_server = TCPServer.new("127.0.0.1", 0)
    @servers = [@back_server]
    accept(@back_server) { |io| serve_back(io) }
    if @front
      server = TCPServer.new("127.0.0.1", 0)
      @servers << server
      accept(server) { |io| @front.in?(:h2, :h2_strict) ? serve_h2(io) : serve_front(io) }
      @port = server.local_address.port
    else
      @port = @back_server.local_address.port
    end
  end

  def close : Nil
    @servers.each { |s| s.close rescue nil }
    @idle.each { |c| c.io.close rescue nil }
  end

  private def accept(server : TCPServer, &handler : TCPSocket -> Nil) : Nil
    spawn do
      while io = server.accept?
        serve(io, handler)
      end
    end
  end

  private def serve(io : TCPSocket, handler : TCPSocket -> Nil) : Nil
    spawn do
      io.read_timeout = 5.seconds
      handler.call(io)
    rescue
      # the peer went away
    ensure
      io.close rescue nil
    end
  end

  # One request off the wire as `reads` frames it, nil at the end of the connection.
  private def read_request(io : IO, reads : Symbol) : String?
    head = read_head(io) || return nil
    head + read_body(io, head, reads)
  end

  private def read_head(io : IO) : String?
    head = io.gets("\r\n\r\n") || return nil
    return nil unless head.ends_with?("\r\n\r\n")
    raise BadRequest.new unless head.matches?(/\A[A-Z]+ \S+ HTTP\/1\.1\r\n(?:[^:\r\n]+:[^\r\n]*\r\n)*\r\n\z/)
    head
  end

  private def read_body(io : IO, head : String, reads : Symbol) : String
    chunked = reads == :lenient_te ? /^transfer-encoding\s*: *chunked/im : /^transfer-encoding: *chunked/im
    return "" if reads == :none
    return read_chunks(io) if reads != :cl && head.matches?(chunked)
    io.read_string(head[/^content-length: *(\d+)/im, 1]?.try(&.to_i) || 0)
  end

  private def read_chunks(io : IO) : String
    String.build do |text|
      loop do
        line = io.gets("\r\n") || raise IO::EOFError.new
        size = line.chomp.to_i?(16) || raise BadRequest.new
        text << line << io.read_string(size + 2)
        break if size == 0
      end
    end
  end

  private def serve_back(io : TCPSocket, conn : BackConn? = nil) : Nil
    @gives_up.try { |span| io.read_timeout = span }
    while head = read_head(io)
      line = head.lines.first
      early = @early && line.starts_with?("POST")
      read_body(io, head, @back) unless early
      @answered << line
      status, body = early ? {405, "no POST"} : page(line.split(' ')[1])
      io << "HTTP/1.1 " << status << " X\r\nContent-Length: " << body.bytesize << "\r\n\r\n" << body
      io.flush
      read_body(io, head, @back) if early
    end
  rescue IO::TimeoutError
    io << "HTTP/1.1 408 X\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
    io.flush
  rescue BadRequest
    io << "HTTP/1.1 400 X\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
    io.flush
  end

  private def page(target : String) : {Int32, String}
    target.partition('?').first == "/" ? @home.call(target) : @missing.call(target)
  end

  private def dial : BackConn
    io = TCPSocket.new("127.0.0.1", @back_server.local_address.port)
    io.read_timeout = 5.seconds
    BackConn.new(io)
  end

  # Writes one request on a back-end connection and reads one answer.
  private def forward(conn : BackConn, raw : String) : String
    conn.io << raw
    conn.io.flush
    head = conn.io.gets("\r\n\r\n") || raise IO::EOFError.new
    conn.dead = true if head.includes?("Connection: close")
    head + conn.io.read_string(head[/^content-length: *(\d+)/im, 1].to_i)
  end

  private def relay(own : BackConn?, raw : String) : {BackConn, String}
    conn = own || @idle.pop? || dial
    answer = forward(conn, raw)
    @idle << conn if own.nil? && @pool == :shared && !conn.dead?
    {conn, answer.sub("\r\n", "\r\nVia: lab\r\n")}
  end

  private def serve_front(io : TCPSocket) : Nil
    own = nil.as(BackConn?)
    while raw = read_request(io, @front || :cl)
      if @refuse_both && raw.matches?(/^content-length/im) && raw.matches?(/^transfer-encoding/im)
        io << "HTTP/1.1 400 X\r\nVia: lab\r\nContent-Length: 0\r\n\r\n"
      else
        conn, answer = relay(own, raw)
        own = conn if @pool == :locked
        io << answer
      end
      io.flush
    end
  rescue BadRequest
    io << "HTTP/1.1 400 X\r\nVia: lab\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
    io.flush
  ensure
    own.try(&.io.close) rescue nil
  end

  private def serve_h2(io : TCPSocket) : Nil
    preface = Bytes.new(Frame::PREFACE.size)
    return unless io.read_fully?(preface)
    io.write(Frame::Header.new(Frame::Type::Settings.value, 0_u8, 0_u32, Bytes.empty).to_bytes)
    io.flush
    dec = HPACK::Decoder.new
    enc = HPACK::Encoder.new
    block = IO::Memory.new
    fields = [] of {String, String}
    body = IO::Memory.new
    own = nil.as(BackConn?)
    while f = Frame.read(io)
      case f.frame_type
      when Frame::Type::Headers, Frame::Type::Continuation
        block.write(f.payload)
        if f.end_headers?
          fields = dec.decode(block.to_slice).map { |(n, v)| {n, v} }
          block.clear
        end
      when Frame::Type::Data
        body.write(f.payload)
      else
        next
      end
      next unless f.end_stream? && !fields.empty?
      conn, answer = relay(own, downgrade(fields, body.to_s))
      own = conn if @pool == :locked
      body.clear
      answer_h2(io, enc, f.stream_id, answer)
    end
  ensure
    own.try(&.io.close) rescue nil
  end

  private def downgrade(fields : Array({String, String}), body : String) : String
    fields = fields.reject(&.[0].in?("content-length", "transfer-encoding")) if @front == :h2_strict
    get = ->(name : String) { fields.find { |(n, _)| n == name }.try(&.[1]) }
    String.build do |text|
      text << get.call(":method") << ' ' << get.call(":path") << " HTTP/1.1\r\nHost: " << get.call(":authority") << "\r\n"
      fields.each { |(n, v)| text << n << ": " << v << "\r\n" unless n.starts_with?(':') }
      text << "Content-Length: " << body.bytesize << "\r\n" unless get.call("content-length") || get.call("transfer-encoding") || body.empty?
      text << "\r\n" << body
    end
  end

  private def answer_h2(io : TCPSocket, enc : HPACK::Encoder, stream : UInt32, answer : String) : Nil
    head, _, body = answer.partition("\r\n\r\n")
    block = enc.encode([{":status", head.split(' ')[1]}])
    io.write(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, stream, block).to_bytes)
    io.write(Frame::Header.new(Frame::Type::Data.value, Frame::END_STREAM, stream, body.to_slice).to_bytes)
    io.flush
  end
end
