require "../../time_slice"
require "./conn"
require "./tls"

{% unless flag?(:without_http3) %}
  module Gori::Proxy::Quic
    # The accepting side's `Wire`: one UDP socket shared by every connection made to it.
    #
    # UDP has no accept(2). Every datagram for every client lands on the one socket, and the
    # destination connection id in its header is what says whose it is (RFC 9000 §5.2). So
    # this is a router: decode the id, look the connection up, feed it — or, for an Initial
    # packet naming an id nobody holds, make the connection.
    #
    # ## What it deliberately does not do
    #
    # * **Retry** (RFC 9000 §8.1.2). Address validation falls to the 3× anti-amplification
    #   limit ngtcp2 enforces on an unvalidated path, which is the protection a proxy on the
    #   operator's own network needs. A Retry would also cost every connection a round trip.
    # * **Stateless reset.** A datagram for a connection id nobody holds is dropped. The peer
    #   finds out through its idle timeout, as it does when the packet is simply lost.
    # * **0-RTT.** The TLS context issues no session tickets (`Tls.server_context`), so a
    #   client has nothing to resume with and never sends early data. Replay-safe by
    #   construction rather than by a per-request judgement (#825).
    class Listener
      include Wire

      # Connections one listener holds at once. Past it an Initial is dropped unanswered: the
      # client retransmits, and a slot freed in the meantime takes it.
      MAX_CONNS = 1024

      getter local_address : ::Socket::IPAddress
      getter? closed : Bool = false

      @conns = {} of Bytes => Conn
      @live = Set(Conn).new

      # `select_certificate` is asked, once the ClientHello has named a host, to install that
      # host's certificate on the handshake (`Tls.install_leaf`), and may refuse it by
      # returning false. `handler` then runs in its own fiber per accepted connection, before
      # the handshake has finished.
      def initialize(@socket : UDPSocket, @context : OpenSSL::SSL::Context::Server, *,
                     @limits : Limits = Limits.new(max_bidi: 100_u64),
                     @select_certificate : Proc(String?, LibSSL::SSL, Bool),
                     &@handler : Conn ->)
        @local_address = @socket.local_address
      end

      def size : Int32
        @live.size
      end

      # Read datagrams until the socket closes. Blocks: run it in its own fiber.
      def run : Nil
        buf = Bytes.new(65_536)
        packets = 0_i64
        until @closed
          n, from = @socket.receive(buf)
          begin
            dispatch(buf[0, n], from)
          rescue ex
            # One bad datagram, or one connection's failure, is never the listener's.
            ::Log.debug(exception: ex) { "quic listener: datagram from #{from} dropped" }
          end
          packets &+= 1
          TimeSlice.tick(packets)
        end
      rescue ex : IO::Error
        ::Log.warn(exception: ex) { "quic listener on #{@local_address} stopped" } unless @closed
      end

      def close : Nil
        return if @closed
        @closed = true
        @live.to_a.each(&.close)
        @socket.close
      rescue IO::Error
      end

      def send_datagram(bytes : Bytes, to : ::Socket::IPAddress) : Nil
        @socket.send(bytes, to)
      end

      def register_cid(cid : Bytes, conn : Conn) : Nil
        @conns[cid] = conn
      end

      def retire_cid(cid : Bytes) : Nil
        @conns.delete(cid)
      end

      def forget(conn : Conn) : Nil
        @live.delete(conn)
      end

      private def dispatch(packet : Bytes, from : ::Socket::IPAddress) : Nil
        vc = uninitialized LibNgtcp2::VersionCid
        rv = LibNgtcp2.pkt_decode_version_cid(pointerof(vc), packet, packet.size, Conn::CID_LEN)
        if rv == LibNgtcp2::ERR_VERSION_NEGOTIATION
          negotiate_version(vc, from)
          return
        end
        return unless rv == 0
        if conn = @conns[Bytes.new(vc.dcid, vc.dcidlen)]?
          conn.feed(packet, from)
          return
        end
        accept(packet, from)
      end

      private def accept(packet : Bytes, from : ::Socket::IPAddress) : Nil
        hd = uninitialized LibNgtcp2::PktHd
        # Anything but a well-formed Initial for a connection this listener does not know is
        # a stray: a late packet for a connection already gone, or noise.
        return unless LibNgtcp2.accept(pointerof(hd), packet, packet.size) == 0
        return if @live.size >= MAX_CONNS
        conn = Conn.server(self, from, @context, hd, limits: @limits)
        conn.on_client_hello = @select_certificate
        @live << conn
        conn.feed(packet, from)
        return if conn.dead?
        handler = @handler
        spawn(name: "gori-quic-conn") do
          handler.call(conn)
        rescue ex
          ::Log.debug(exception: ex) { "quic connection handler raised" }
          conn.close
        end
      end

      # RFC 9000 §6: a version this endpoint does not speak is answered with the ones it does.
      private def negotiate_version(vc : LibNgtcp2::VersionCid, to : ::Socket::IPAddress) : Nil
        versions = StaticArray[LibNgtcp2::PROTO_VER_V1]
        buf = uninitialized UInt8[256]
        n = LibNgtcp2.pkt_write_version_negotiation(buf.to_unsafe, buf.size, Random::Secure.rand(UInt8),
          vc.scid, vc.scidlen, vc.dcid, vc.dcidlen, versions.to_unsafe, versions.size)
        return unless n > 0
        @socket.send(buf.to_slice[0, n], to)
      rescue IO::Error
      end
    end
  end
{% end %}
