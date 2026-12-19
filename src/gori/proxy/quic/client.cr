require "./conn"

{% unless flag?(:without_http3) %}
  module Gori::Proxy::Quic
    # The dialling side's `Wire`: one UDP socket for one connection.
    #
    # The socket is connected (`Upstream.connect_udp`), which is what makes a closed port
    # fail fast: the kernel turns the ICMP port-unreachable into ECONNREFUSED on the next
    # send or receive, where an unconnected socket would hear nothing and sit out the whole
    # handshake timeout. Linux delivers that error only with `IP_RECVERR` set. That
    # distinction is most of what "this origin has no HTTP/3" looks like from here.
    class Client
      include Wire

      getter local_address : ::Socket::IPAddress
      getter? closed : Bool = false

      # Dial `remote` and finish the handshake. Raises `Quic::Error` on any failure, with the
      # connection already torn down.
      def self.connect(remote : ::Socket::IPAddress, context : OpenSSL::SSL::Context::Client, *,
                       sni : String?, verify_host : String?, timeout : Time::Span = 10.seconds,
                       alpn : String = "h3", limits : Limits = Limits.new) : Conn
        socket = nil.as(UDPSocket?)
        begin
          socket = Upstream.connect_udp(remote)
          wire = new(socket)
        rescue ex : IO::Error
          # `connect_udp` already closed a socket it failed to connect. Close only one it returned.
          socket.try(&.close)
          raise Quic::Error.new(:connect, "could not open a UDP socket to #{remote}: #{ex.message}")
        end
        begin
          conn = Conn.client(wire, remote, context, sni: sni, verify_host: verify_host, alpn: alpn,
            limits: limits.copy_with(handshake_timeout: timeout))
        rescue ex
          wire.close
          raise ex
        end
        wire.attach(conn)
        conn.await_handshake(timeout)
        conn
      end

      protected def initialize(@socket : UDPSocket)
        @local_address = @socket.local_address
      end

      protected def attach(conn : Conn) : Nil
        spawn(name: "gori-quic-client") { read_loop(conn) }
      end

      def send_datagram(bytes : Bytes, to : ::Socket::IPAddress) : Nil
        @socket.send(bytes)
      rescue ex : IO::Error
        # A refused datagram surfaces on the next call, send or receive; let the reader, which
        # knows how to name it, be the one to end the connection.
        raise ex if @closed
      end

      def forget(conn : Conn) : Nil
        close
      end

      def close : Nil
        return if @closed
        @closed = true
        @socket.close
      rescue IO::Error
      end

      private def read_loop(conn : Conn) : Nil
        buf = Bytes.new(65_536)
        remote = conn.remote
        until @closed
          n, _ = @socket.receive(buf)
          conn.feed(buf[0, n], remote)
        end
      rescue ex : IO::Error
        return if @closed
        refused = ex.os_error == Errno::ECONNREFUSED
        message = refused ? "UDP port #{conn.remote.port} refused the packet: nothing is listening for QUIC there" : "the UDP socket failed: #{ex.message}"
        conn.fail(Quic::Error.new(:connect, message), notify_peer: false)
      rescue ex
        conn.fail(Quic::Error.new(:protocol, "QUIC reader: #{ex.message}"), notify_peer: false)
      end
    end
  end
{% end %}
