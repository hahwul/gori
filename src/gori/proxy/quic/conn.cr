require "./lib"
require "./stream"
require "../../unicode_reveal"

{% unless flag?(:without_http3) %}
  module Gori::Proxy::Quic
    # ngtcp2 wants time as nanoseconds on any monotonic clock (`ngtcp2_tstamp`) and treats
    # UINT64_MAX as "never". Counting from process start plus a second keeps it small and
    # never zero, which the library also reads as unset in places.
    CLOCK_ORIGIN = Time.instant

    def self.now : UInt64
      (Time.instant - CLOCK_ORIGIN).total_nanoseconds.to_u64 + 1_000_000_000_u64
    end

    # Where a connection's datagrams go and which socket address it calls its own. A client
    # connection owns one socket (`Client`); a listener shares one among every connection it
    # accepted and routes inbound datagrams by connection id (`Listener`).
    module Wire
      abstract def send_datagram(bytes : Bytes, to : ::Socket::IPAddress) : Nil
      abstract def local_address : ::Socket::IPAddress
      abstract def closed? : Bool

      # A listener learns every connection id a connection answers to; a client has no table.
      def register_cid(cid : Bytes, conn : Conn) : Nil
      end

      def retire_cid(cid : Bytes) : Nil
      end

      def forget(conn : Conn) : Nil
      end
    end

    # The flow-control windows and stream counts gori advertises (RFC 9000 §18.2).
    #
    # The windows are what a slow reader makes gori buffer, per stream and per connection,
    # so they are a memory bound as much as a throughput knob. `max_bidi` is how many request
    # streams the PEER may hold open at once: 0 on a client, because an HTTP/3 server never
    # opens one (RFC 9114 §6.1).
    record Limits,
      stream_window : UInt64 = 1_u64 << 20,
      conn_window : UInt64 = 8_u64 << 20,
      max_bidi : UInt64 = 0_u64,
      max_uni : UInt64 = 16_u64,
      idle_timeout : Time::Span = 30.seconds,
      handshake_timeout : Time::Span = 10.seconds

    # One QUIC connection: an `ngtcp2_conn`, the `SSL` doing its handshake, and the streams
    # riding it.
    #
    # ## How it runs on the fiber scheduler (P6)
    #
    # ngtcp2 is sans-IO: it never touches a socket and never blocks. Every call into it is
    # therefore atomic as far as Crystal's cooperative scheduler is concerned, and that is the
    # whole concurrency story. Three kinds of fiber drive a connection:
    #
    # * the socket's reader, which hands each datagram to `feed`;
    # * this connection's timer fiber, which sleeps until `ngtcp2_conn_get_expiry` (loss
    #   detection, pacing, idle, keep-alive) and calls `ngtcp2_conn_handle_expiry`;
    # * any fiber that writes to a stream.
    #
    # All three end in `flush`, the one place packets are built and sent. `flush` is also the
    # one place a fiber can yield with the connection half-driven (a UDP send that would
    # block), so it is guarded: a second caller marks `@flush_again` and leaves, and the
    # native handles are freed only once no `flush` is on a stack (`release`).
    #
    # Nothing here may run under `-Dpreview_mt` (AGENTS.md invariant 3).
    class Conn
      # RFC 9114 §8.1 — the code a clean application close carries.
      H3_NO_ERROR = 0x0100_u64

      # Length of the connection ids gori issues. Fixed, because a short-header packet does not
      # say how long its destination id is: the receiver has to know (RFC 9000 §17.3).
      CID_LEN = 18

      @@live = Set(Conn).new

      getter? server : Bool
      getter limits : Limits
      # The peer's address as last validated (a server follows the client across a migration).
      getter remote : ::Socket::IPAddress
      # The SNI the client sent, set on a server once the ClientHello is in.
      property server_name : String?
      # Called on a server when the ClientHello arrives, to install the certificate for
      # `server_name` on the handshake's `SSL`. Returning false refuses the handshake.
      property on_client_hello : Proc(String?, LibSSL::SSL, Bool)?
      # Why this connection ended, once it has. nil while it is alive.
      getter error : Quic::Error?
      # The ALPN token the handshake settled on.
      getter alpn : String?

      @conn : LibNgtcp2::Conn = Pointer(Void).null
      @ssl : LibSSL::SSL
      @ossl_ctx : Void* = Pointer(Void).null
      @conn_ref : Pointer(LibNgtcp2Crypto::ConnRef)
      # Held so the Crystal wrapper's finalizer cannot free the `SSL_CTX` under a live `SSL`.
      @context : OpenSSL::SSL::Context
      @streams = {} of Int64 => Stream
      @ready = Deque(Stream).new
      @incoming = Deque(Stream).new
      @incoming_signal = Channel(Nil).new(1)
      @streams_signal = Channel(Nil).new(1)
      @handshake = Channel(Nil).new(1)
      @wake = Channel(Nil).new(1)
      @tx = Bytes.new(LibNgtcp2::MAX_PMTUD_UDP_PAYLOAD_SIZE + 64)
      @cids = [] of Bytes
      @handshake_done = false
      @dead = false
      @released = false
      @flushing = false
      @flush_again = false
      @corked = 0
      @local : ::Socket::IPAddress

      # Dial side. `context` carries the trust store, verification mode and key log; `sni` is
      # what the ClientHello names and `verify_host` what the certificate must match (they
      # differ under an SNI override, exactly as on the TCP path).
      def self.client(wire : Wire, remote : ::Socket::IPAddress, context : OpenSSL::SSL::Context::Client,
                      *, sni : String?, verify_host : String?, alpn : String = "h3",
                      limits : Limits = Limits.new) : Conn
        new(wire, remote, context, server: false, alpn: alpn, limits: limits).tap do |conn|
          conn.start_client(sni, verify_host)
        end
      end

      # Accept side, for the Initial packet whose header is `hd`.
      def self.server(wire : Wire, remote : ::Socket::IPAddress, context : OpenSSL::SSL::Context::Server,
                      hd : LibNgtcp2::PktHd, *, limits : Limits = Limits.new(max_bidi: 100_u64)) : Conn
        new(wire, remote, context, server: true, alpn: "h3", limits: limits).tap do |conn|
          conn.start_server(hd)
        end
      end

      protected def initialize(@wire : Wire, @remote : ::Socket::IPAddress, @context : OpenSSL::SSL::Context,
                               *, @server : Bool, alpn : String, @limits : Limits)
        Quic.init_crypto
        @expected_alpn = alpn
        @local = @wire.local_address
        @ssl = LibSSL.ssl_new(@context)
        raise Quic::Error.new(:tls, "SSL_new failed") if @ssl.null?
        @conn_ref = Pointer(LibNgtcp2Crypto::ConnRef).malloc(1)
        @conn_ref.value.get_conn = GET_CONN.pointer
        @conn_ref.value.user_data = self.as(Void*)
      end

      protected def start_client(sni : String?, verify_host : String?) : Nil
        raise Quic::Error.new(:tls, "could not configure the TLS session for QUIC") unless LibNgtcp2Crypto.ossl_configure_client_session(@ssl) == 0
        LibSSL.gori_ssl_set_ex_data(@ssl, 0, @conn_ref.as(Void*))
        LibSSL.gori_ssl_set_connect_state(@ssl)
        wire_alpn = Bytes.new(@expected_alpn.bytesize + 1)
        wire_alpn[0] = @expected_alpn.bytesize.to_u8
        @expected_alpn.to_slice.copy_to(wire_alpn + 1)
        LibSSL.gori_ssl_set_alpn_protos(@ssl, wire_alpn, wire_alpn.size.to_u32)
        if name = sni
          # SSL_CTRL_SET_TLSEXT_HOSTNAME, TLSEXT_NAMETYPE_host_name. An IP literal is not a
          # server name (RFC 6066 §3), so none is sent for one.
          LibSSL.ssl_ctrl(@ssl, 55, 0, name.to_unsafe.as(Void*)) unless ::Socket::IPAddress.valid?(name)
        end
        if (host = verify_host) && @context.verify_mode != OpenSSL::SSL::VerifyMode::NONE
          param = LibSSL.ssl_get0_param(@ssl)
          ok = if ::Socket::IPAddress.valid?(host)
                 LibCrypto.x509_verify_param_set1_ip_asc(param, host)
               else
                 LibCrypto.x509_verify_param_set1_host(param, host, 0)
               end
          raise Quic::Error.new(:tls, "could not pin the certificate name #{host.inspect}") unless ok == 1
        end

        dcid = random_cid(CID_LEN)
        scid = random_cid(CID_LEN)
        callbacks, settings, params = prepare
        path = uninitialized LibNgtcp2::Path
        local_sa = @local.to_unsafe
        remote_sa = @remote.to_unsafe
        path.local.addr = local_sa
        path.local.addrlen = @local.size
        path.remote.addr = remote_sa
        path.remote.addrlen = @remote.size
        path.user_data = Pointer(Void).null
        rv = LibNgtcp2.conn_client_new(out conn, pointerof(dcid), pointerof(scid), pointerof(path),
          LibNgtcp2::PROTO_VER_V1, Quic.callbacks_version, pointerof(callbacks),
          LibNgtcp2::SETTINGS_V1, pointerof(settings), LibNgtcp2::TRANSPORT_PARAMS_V1,
          pointerof(params), nil, self.as(Void*))
        raise Quic::Error.new(:protocol, "ngtcp2_conn_client_new: #{Quic.strerror(rv)}") unless rv == 0
        @conn = conn
        attach_tls
        @@live << self
        spawn(name: "gori-quic-timer") { timer_loop }
        flush
      end

      protected def start_server(hd : LibNgtcp2::PktHd) : Nil
        raise Quic::Error.new(:tls, "could not configure the TLS session for QUIC") unless LibNgtcp2Crypto.ossl_configure_server_session(@ssl) == 0
        LibSSL.gori_ssl_set_ex_data(@ssl, 0, @conn_ref.as(Void*))
        LibSSL.gori_ssl_set_accept_state(@ssl)

        scid = random_cid(CID_LEN)
        callbacks, settings, params = prepare
        params.original_dcid = hd.dcid
        params.original_dcid_present = 1
        path = uninitialized LibNgtcp2::Path
        local_sa = @local.to_unsafe
        remote_sa = @remote.to_unsafe
        path.local.addr = local_sa
        path.local.addrlen = @local.size
        path.remote.addr = remote_sa
        path.remote.addrlen = @remote.size
        path.user_data = Pointer(Void).null
        peer_scid = hd.scid
        rv = LibNgtcp2.conn_server_new(out conn, pointerof(peer_scid), pointerof(scid), pointerof(path),
          hd.version, Quic.callbacks_version, pointerof(callbacks), LibNgtcp2::SETTINGS_V1,
          pointerof(settings), LibNgtcp2::TRANSPORT_PARAMS_V1, pointerof(params), nil, self.as(Void*))
        raise Quic::Error.new(:protocol, "ngtcp2_conn_server_new: #{Quic.strerror(rv)}") unless rv == 0
        @conn = conn
        attach_tls
        @@live << self
        # The client keeps addressing its Initial packets to the id it invented until it
        # learns ours, so both name this connection for now.
        adopt_cid(Quic.cid_bytes(hd.dcid))
        adopt_cid(Quic.cid_bytes(scid))
        spawn(name: "gori-quic-timer") { timer_loop }
      end

      private def attach_tls : Nil
        raise Quic::Error.new(:tls, "ngtcp2_crypto_ossl_ctx_new failed") unless LibNgtcp2Crypto.ossl_ctx_new(out octx, @ssl) == 0
        @ossl_ctx = octx
        LibNgtcp2.conn_set_tls_native_handle(@conn, octx)
      end

      private def prepare : {LibNgtcp2::Callbacks, LibNgtcp2::Settings, LibNgtcp2::TransportParams}
        callbacks = LibNgtcp2::Callbacks.new
        if @server
          callbacks.recv_client_initial = (->LibNgtcp2Crypto.recv_client_initial_cb).pointer
        else
          callbacks.client_initial = (->LibNgtcp2Crypto.client_initial_cb).pointer
          callbacks.recv_retry = (->LibNgtcp2Crypto.recv_retry_cb).pointer
        end
        callbacks.recv_crypto_data = (->LibNgtcp2Crypto.recv_crypto_data_cb).pointer
        callbacks.encrypt = (->LibNgtcp2Crypto.encrypt_cb).pointer
        callbacks.decrypt = (->LibNgtcp2Crypto.decrypt_cb).pointer
        callbacks.hp_mask = (->LibNgtcp2Crypto.hp_mask_cb).pointer
        callbacks.update_key = (->LibNgtcp2Crypto.update_key_cb).pointer
        callbacks.delete_crypto_aead_ctx = (->LibNgtcp2Crypto.delete_crypto_aead_ctx_cb).pointer
        callbacks.delete_crypto_cipher_ctx = (->LibNgtcp2Crypto.delete_crypto_cipher_ctx_cb).pointer
        callbacks.get_path_challenge_data = (->LibNgtcp2Crypto.get_path_challenge_data_cb).pointer
        callbacks.version_negotiation = (->LibNgtcp2Crypto.version_negotiation_cb).pointer
        callbacks.rand = ON_RAND.pointer
        callbacks.get_new_connection_id = ON_NEW_CID.pointer
        callbacks.remove_connection_id = ON_REMOVE_CID.pointer
        callbacks.handshake_completed = ON_HANDSHAKE_COMPLETED.pointer
        callbacks.recv_stream_data = ON_STREAM_DATA.pointer
        callbacks.acked_stream_data_offset = ON_ACKED.pointer
        callbacks.stream_open = ON_STREAM_OPEN.pointer
        callbacks.stream_close = ON_STREAM_CLOSE.pointer
        callbacks.stream_reset = ON_STREAM_RESET.pointer
        # Read only by an ngtcp2 handed CALLBACKS_V4; an older one never looks this far.
        callbacks.recv_stop_sending = ON_STOP_SENDING.pointer
        callbacks.extend_max_stream_data = ON_EXTEND_STREAM_DATA.pointer
        callbacks.extend_max_local_streams_bidi = ON_EXTEND_STREAMS.pointer
        callbacks.extend_max_local_streams_uni = ON_EXTEND_STREAMS.pointer

        settings = uninitialized LibNgtcp2::Settings
        LibNgtcp2.settings_default(LibNgtcp2::SETTINGS_V1, pointerof(settings))
        settings.initial_ts = Quic.now
        settings.handshake_timeout = @limits.handshake_timeout.total_nanoseconds.to_u64
        settings.cc_algo = LibNgtcp2::CC_ALGO_CUBIC
        # Path MTU discovery needs the don't-fragment bit, which Crystal's UDPSocket does not
        # set: without it a probe is fragmented, arrives, and "proves" a path that drops the
        # real thing. Every datagram stays at the 1200 bytes QUIC guarantees (RFC 9000 §14).
        settings.no_pmtud = 1

        params = uninitialized LibNgtcp2::TransportParams
        LibNgtcp2.transport_params_default(LibNgtcp2::TRANSPORT_PARAMS_V1, pointerof(params))
        params.initial_max_stream_data_bidi_local = @limits.stream_window
        params.initial_max_stream_data_bidi_remote = @limits.stream_window
        params.initial_max_stream_data_uni = @limits.stream_window
        params.initial_max_data = @limits.conn_window
        params.initial_max_streams_bidi = @limits.max_bidi
        params.initial_max_streams_uni = @limits.max_uni
        params.max_idle_timeout = @limits.idle_timeout.total_nanoseconds.to_u64
        params.active_connection_id_limit = 4
        {callbacks, settings, params}
      end

      private def random_cid(len : Int32) : LibNgtcp2::Cid
        cid = LibNgtcp2::Cid.new
        cid.datalen = len
        Random::Secure.random_bytes(cid.data.to_slice[0, len])
        cid
      end

      # ---- handshake ----------------------------------------------------------------------

      def handshake_done? : Bool
        @handshake_done
      end

      # How late a cancelled `await_handshake` may notice: the TCP dial's own interval.
      CANCEL_POLL = Upstream::CancelWatch::POLL

      # Block until the handshake finishes. Raises the connection's error when it fails, and a
      # `:timeout` when `timeout` passes first (the connection is closed in that case).
      # `cancel` turning true ends the wait as a `:timeout` too, `CANCEL_POLL` late at most.
      def await_handshake(timeout : Time::Span, cancel : Proc(Bool)? = nil) : Nil
        deadline = Time.instant + timeout
        until @handshake_done
          raise_if_dead
          left = deadline - Time.instant
          if left <= Time::Span.zero
            fail(Quic::Error.new(:timeout, "the QUIC handshake did not finish within #{timeout.total_seconds.round(1)}s"))
            raise_if_dead
          end
          if cancel
            if cancel.call
              fail(Quic::Error.new(:timeout, "the QUIC handshake was cancelled"))
              raise_if_dead
            end
            left = {left, CANCEL_POLL}.min
          end
          select
          when @handshake.receive?
          when timeout(left)
          end
        end
      end

      # ---- streams ------------------------------------------------------------------------

      # Open a bidirectional stream, waiting up to `timeout` for the peer to allow one more.
      def open_bidi(timeout : Time::Span = 10.seconds) : Stream
        open_stream(true, timeout)
      end

      def open_uni(timeout : Time::Span = 10.seconds) : Stream
        open_stream(false, timeout)
      end

      private def open_stream(bidi : Bool, timeout : Time::Span) : Stream
        deadline = Time.instant + timeout
        loop do
          raise_if_dead
          id = 0_i64
          rv = if bidi
                 LibNgtcp2.conn_open_bidi_stream(@conn, pointerof(id), nil)
               else
                 LibNgtcp2.conn_open_uni_stream(@conn, pointerof(id), nil)
               end
          if rv == 0
            stream = Stream.new(self, id, local: true)
            @streams[id] = stream
            return stream
          end
          unless rv == LibNgtcp2::ERR_STREAM_ID_BLOCKED
            raise Quic::Error.new(:protocol, "could not open a stream: #{Quic.strerror(rv)}")
          end
          left = deadline - Time.instant
          raise Quic::Error.new(:timeout, "the peer did not allow another stream within #{timeout.total_seconds.round(1)}s") if left <= Time::Span.zero
          select
          when @streams_signal.receive?
          when timeout(left)
          end
        end
      end

      # How many more bidirectional streams the peer lets this side open right now.
      def bidi_streams_left : UInt64
        return 0_u64 if @dead
        LibNgtcp2.conn_get_streams_bidi_left(@conn)
      end

      # The next stream the PEER opened, or nil once the connection has ended. Raises
      # `IO::TimeoutError` when `timeout` passes with none.
      def accept_stream(timeout : Time::Span? = nil) : Stream?
        loop do
          if stream = @incoming.shift?
            return stream
          end
          return nil if @dead
          if span = timeout
            select
            when @incoming_signal.receive?
            when timeout(span)
              raise IO::TimeoutError.new("no stream arrived within #{span.total_seconds.round(1)}s")
            end
          else
            @incoming_signal.receive?
          end
        end
      end

      # Batch the block's stream writes: none of them sends a packet by itself, and the block's
      # end sends everything queued in one burst — so writes to several streams share
      # datagrams instead of going out one write at a time.
      #
      # It batches, it does not hold. A write that fills the send buffer still flushes and
      # waits (a large body inside a corked block must not deadlock), and a datagram arriving
      # from the peer still gets its answer. What decides that a race's last bytes leave
      # together is therefore that the block queues them WITHOUT yielding the fiber: a few
      # bytes per stream, no blocking call between them.
      def corked(&)
        @corked += 1
        begin
          yield
        ensure
          @corked -= 1
          flush if @corked == 0
        end
      end

      # ---- the stream side of the contract (called by `Stream`) ----------------------------

      protected def stream_ready(stream : Stream) : Nil
        return if @dead
        unless stream.queued?
          stream.queued = true
          @ready << stream
        end
        flush if @corked == 0
      end

      # The reader took `n` bytes: give the peer that much window back (RFC 9000 §4.1).
      #
      # The update has to be written here. `poke` only wakes the timer to re-read expiry, and
      # a peer blocked on this window sends nothing that would enter `feed` and flush, so the
      # credit would sit until the idle timeout — long after the peer's own read has given up.
      protected def consumed(stream : Stream, n : Int) : Nil
        return if @dead || n <= 0
        LibNgtcp2.conn_extend_max_stream_offset(@conn, stream.id, n.to_u64) unless stream.finished?
        LibNgtcp2.conn_extend_max_offset(@conn, n.to_u64)
        flush
      end

      protected def reset_stream(stream : Stream, code : UInt64) : Nil
        return if @dead
        LibNgtcp2.conn_shutdown_stream_write(@conn, 0, stream.id, code)
        flush if @corked == 0
      end

      protected def stop_stream(stream : Stream, code : UInt64) : Nil
        return if @dead
        LibNgtcp2.conn_shutdown_stream_read(@conn, 0, stream.id, code)
        flush if @corked == 0
      end

      def dead? : Bool
        @dead
      end

      # Keep the connection from idling out: send a PING whenever nothing else has been sent
      # for `span` (RFC 9000 §10.1.2). nil stops doing so. A relay turns it on for as long as
      # an exchange is open on a connection — one held at Intercept, or a response nobody has
      # started yet — and off again so an unused connection still ends on its own.
      def keep_alive=(span : Time::Span?) : Nil
        return if @dead || @released
        LibNgtcp2.conn_set_keep_alive_timeout(@conn, span ? span.total_nanoseconds.to_u64 : UInt64::MAX)
        poke
      end

      def raise_if_dead : Nil
        return unless @dead
        raise(@error || Quic::Error.new(:closed, "the QUIC connection is closed"))
      end

      # ---- inbound ------------------------------------------------------------------------

      # One datagram from the socket. `remote` is where it came from, which is how a server
      # notices a client that changed address (NAT rebinding, migration): ngtcp2 validates the
      # new path itself and `flush` follows whichever path it chose.
      def feed(packet : Bytes, remote : ::Socket::IPAddress) : Nil
        return if @dead
        path = uninitialized LibNgtcp2::Path
        local_sa = @local.to_unsafe
        remote_sa = remote.to_unsafe
        path.local.addr = local_sa
        path.local.addrlen = @local.size
        path.remote.addr = remote_sa
        path.remote.addrlen = remote.size
        path.user_data = Pointer(Void).null
        pi = LibNgtcp2::PktInfo.new
        rv = calling_back do
          LibNgtcp2.conn_read_pkt(@conn, pointerof(path), LibNgtcp2::PKT_INFO_V1, pointerof(pi),
            packet, packet.size, Quic.now)
        end
        if rv == 0
          flush
        elsif !@dead # a callback can already have ended the connection, and freed it
          read_failed(rv)
        end
      end

      # An ngtcp2 call that runs this connection's callbacks. The library forbids writing to a
      # connection, or deleting it, from inside one, and a callback can ask for both: a peer's
      # RESET_STREAM returns credit, which flushes, and a flush whose send fails ends the
      # connection. So `flush` and `release` wait here as they do for a flush in progress.
      private def calling_back(& : -> Int32) : Int32
        return yield if @flushing
        @flushing = true
        begin
          yield
        ensure
          @flushing = false
          release if @dead
        end
      end

      private def read_failed(rv : Int32) : Nil
        case rv
        when LibNgtcp2::ERR_DRAINING
          # The peer closed the connection (RFC 9000 §10.2.2): nothing more may be sent.
          fail(peer_close_error, notify_peer: false)
        when LibNgtcp2::ERR_DROP_CONN, LibNgtcp2::ERR_RETRY
          # ERR_RETRY asks a server to answer with a Retry packet, which gori does not use:
          # address validation is left to ngtcp2's anti-amplification limit.
          fail(Quic::Error.new(:protocol, "the QUIC connection was dropped: #{Quic.strerror(rv)}"), notify_peer: false)
        when LibNgtcp2::ERR_CRYPTO
          alert = LibNgtcp2.conn_get_tls_alert(@conn)
          fail(tls_error(alert), alert: alert)
        else
          fail(Quic::Error.new(:protocol, "QUIC: #{Quic.strerror(rv)}"), liberr: rv)
        end
      end

      private def peer_close_error : Quic::Error
        cc = LibNgtcp2.conn_get_ccerr(@conn).value
        reason = cc.reasonlen > 0 && !cc.reason.null? ? String.new(Bytes.new(cc.reason, cc.reasonlen)).scrub.strip : ""
        # The PEER's bytes, in a message every surface prints as a send's error: the controls are
        # badged here, once, as `H2Engine.goaway_reason` does.
        reason = UnicodeReveal.visible(reason) || reason
        application = cc.type == LibNgtcp2::CCERR_TYPE_APPLICATION
        detail = reason.empty? ? "" : " (#{reason})"
        if application
          Quic::Error.new(:closed, "the peer closed the connection: #{Quic.h3_error_name(cc.error_code)}#{detail}",
            code: cc.error_code, application: true)
        else
          Quic::Error.new(:closed, "the peer closed the connection: #{Quic.transport_error_name(cc.error_code)}#{detail}",
            code: cc.error_code)
        end
      end

      private def tls_error(alert : UInt8) : Quic::Error
        unless @server
          verify = LibSSL.gori_ssl_get_verify_result(@ssl)
          if verify != 0
            text = String.new(LibCrypto.gori_x509_verify_cert_error_string(verify))
            return Quic::Error.new(:tls_verify, "certificate verify failed: #{text}")
          end
        end
        Quic::Error.new(:tls, "TLS handshake failed#{alert == 0 ? "" : " (alert #{alert}: #{Quic.alert_name(alert)})"}")
      end

      # ---- outbound -----------------------------------------------------------------------

      # Build and send every packet ngtcp2 has for the peer right now.
      def flush : Nil
        return if @dead
        if @flushing
          @flush_again = true
          return
        end
        @flushing = true
        begin
          loop do
            @flush_again = false
            write_packets
            break if @dead || !@flush_again
          end
        ensure
          @flushing = false
          release if @dead
        end
        poke
      end

      private def write_packets : Nil
        ts = Quic.now
        ps = uninitialized LibNgtcp2::PathStorage
        pi = LibNgtcp2::PktInfo.new
        vecs = uninitialized LibNgtcp2::Vec[16]
        sent = 0_u64
        quantum = LibNgtcp2.conn_get_send_quantum(@conn).to_u64
        loop do
          # A connection out of flow-control credit takes no stream data at all; offering some
          # would only be refused stream by stream, and nothing would mark them ready again.
          stream = LibNgtcp2.conn_get_max_data_left(@conn) > 0 ? next_ready : nil
          count, fin, given = stream ? stream.fill(vecs.to_unsafe, 16) : {0, false, 0_u64}
          flags = LibNgtcp2::WRITE_STREAM_FLAG_MORE
          flags |= LibNgtcp2::WRITE_STREAM_FLAG_FIN if fin
          LibNgtcp2.path_storage_zero(pointerof(ps))
          accepted = LibNgtcp2::SSizeT.new(-1)
          n = LibNgtcp2.conn_writev_stream(@conn, pointerof(ps).as(LibNgtcp2::Path*), LibNgtcp2::PKT_INFO_V1,
            pointerof(pi), @tx, @tx.size, pointerof(accepted), flags, stream ? stream.id : -1_i64,
            vecs.to_unsafe, count, ts)
          if n < 0
            case n
            when LibNgtcp2::ERR_WRITE_MORE
              if (s = stream) && accepted >= 0
                s.sent(accepted.to_u64, fin && accepted.to_u64 == given)
                requeue(s)
              end
              next
            when LibNgtcp2::ERR_STREAM_DATA_BLOCKED
              # This stream cannot take data. Another one might. With no stream left, trying
              # again returns the same error and the fiber never yields, so the read timeout
              # and the suite watchdog never run.
              stream.try(&.blocked = true)
              break unless stream
              next
            when LibNgtcp2::ERR_STREAM_SHUT_WR, LibNgtcp2::ERR_STREAM_NOT_FOUND
              stream.try(&.write_refused)
              next
            else
              fail(Quic::Error.new(:protocol, "QUIC: #{Quic.strerror(n.to_i)}"), liberr: n.to_i)
              return
            end
          end
          if s = stream
            s.sent(accepted.to_u64, fin && accepted.to_u64 == given) if accepted >= 0
            requeue(s)
          end
          break if n == 0
          transmit(@tx[0, n], pointerof(ps))
          return if @dead
          # A full send buffer parked this fiber, and the reader may have given ngtcp2 a later time
          # since: it aborts the process on a clock that runs backwards.
          ts = Quic.now
          # The pacer's allowance for one burst. The timer fiber resumes the rest at the time
          # `ngtcp2_conn_update_pkt_tx_time` schedules below.
          sent += n.to_u64
          break if sent >= quantum
        end
        LibNgtcp2.conn_update_pkt_tx_time(@conn, ts)
      end

      private def next_ready : Stream?
        while stream = @ready.shift?
          stream.queued = false
          return stream if stream.sendable?
        end
        nil
      end

      private def requeue(stream : Stream) : Nil
        return if stream.queued? || !stream.sendable?
        stream.queued = true
        @ready << stream
      end

      private def transmit(packet : Bytes, ps : LibNgtcp2::PathStorage*) : Nil
        to = @remote
        if @server
          addr = ps.value.path.remote
          if !addr.addr.null? && addr.addrlen > 0
            chosen = ::Socket::IPAddress.from(addr.addr, addr.addrlen.to_i)
            # ngtcp2 names the path each packet belongs on. A path it switched to is one it
            # has validated, so that is the address the connection now answers.
            @remote = to = chosen unless chosen == @remote
          end
        end
        @wire.send_datagram(packet, to)
      rescue ex : IO::Error | ::Socket::Error
        # EAGAIN is a full send buffer: the datagram never left, and loss recovery resends it.
        # A closed socket, or ICMP port-unreachable on the connected fd, will not recover.
        refused = udp_port_refused?(ex)
        return unless @wire.closed? || refused
        # `@remote` is the path the packet was sent on: the server updates it before the send.
        # A local assigned in the begin is nilable here, because the rescue may run before it.
        message = refused ? "UDP port #{@remote.port} refused the packet: nothing is listening for QUIC there" : "the UDP socket is gone: #{ex.message}"
        fail(Quic::Error.new(:connect, message), notify_peer: false)
      end

      # Linux reports these on the next send once `IP_RECVERR` is set (`Upstream.connect_udp`);
      # the BSDs report `ECONNREFUSED` on a connected UDP socket without that option.
      private def udp_port_refused?(ex : IO::Error) : Bool
        case ex.os_error
        {% if flag?(:win32) %}
        when WinError::WSAECONNREFUSED, WinError::WSAEHOSTUNREACH, WinError::WSAENETUNREACH
          true
        {% else %}
        when Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH
          true
        {% end %}
        else
          false
        end
      end

      # ---- timer --------------------------------------------------------------------------

      private def poke : Nil
        select
        when @wake.send(nil)
        else
        end
      end

      private def timer_loop : Nil
        until @dead
          expiry = LibNgtcp2.conn_get_expiry(@conn)
          now = Quic.now
          if expiry <= now
            rv = calling_back { LibNgtcp2.conn_handle_expiry(@conn, now) }
            if rv != 0
              expired(rv)
              break
            end
            flush
            # A flush already running on another fiber (parked in a UDP send) makes the call
            # above a no-op; yield so that fiber, not this loop, makes the progress.
            Fiber.yield
            next
          end
          if expiry == UInt64::MAX
            @wake.receive?
          else
            select
            when @wake.receive?
            when timeout((expiry - now).nanoseconds)
            end
          end
        end
      rescue ex
        fail(Quic::Error.new(:protocol, "QUIC timer: #{ex.message}"), notify_peer: false)
      end

      private def expired(rv : Int32) : Nil
        case rv
        when LibNgtcp2::ERR_IDLE_CLOSE
          fail(Quic::Error.new(:timeout, "the QUIC connection idled out"), notify_peer: false)
        when LibNgtcp2::ERR_HANDSHAKE_TIMEOUT
          fail(Quic::Error.new(:timeout, "the QUIC handshake timed out (no answer on UDP)"), notify_peer: false)
        else
          fail(Quic::Error.new(:protocol, "QUIC: #{Quic.strerror(rv)}"), liberr: rv)
        end
      end

      # ---- teardown -----------------------------------------------------------------------

      # Close cleanly with an application error code (RFC 9000 §10.2).
      def close(code : UInt64 = H3_NO_ERROR, reason : String = "") : Nil
        return if @dead
        cc = uninitialized LibNgtcp2::Ccerr
        LibNgtcp2.ccerr_default(pointerof(cc))
        LibNgtcp2.ccerr_set_application_error(pointerof(cc), code, reason.to_unsafe, reason.bytesize)
        send_close(pointerof(cc))
        finish(Quic::Error.new(:closed, "the QUIC connection is closed"))
      end

      # End the connection because of `error`. Unless told otherwise the peer is sent a
      # CONNECTION_CLOSE that says why, in whichever of the three forms the cause has.
      protected def fail(error : Quic::Error, *, notify_peer : Bool = true, liberr : Int32? = nil,
                         alert : UInt8? = nil) : Nil
        return if @dead
        if notify_peer
          cc = uninitialized LibNgtcp2::Ccerr
          LibNgtcp2.ccerr_default(pointerof(cc))
          if (a = alert) && a != 0
            LibNgtcp2.ccerr_set_tls_alert(pointerof(cc), a, nil, 0)
          elsif code = liberr
            LibNgtcp2.ccerr_set_liberr(pointerof(cc), code, nil, 0)
          else
            LibNgtcp2.ccerr_set_application_error(pointerof(cc), H3_NO_ERROR, nil, 0)
          end
          send_close(pointerof(cc))
        end
        finish(error)
      end

      private def send_close(cc : LibNgtcp2::Ccerr*) : Nil
        return if LibNgtcp2.conn_in_closing_period(@conn) != 0 || LibNgtcp2.conn_in_draining_period(@conn) != 0
        ps = uninitialized LibNgtcp2::PathStorage
        LibNgtcp2.path_storage_zero(pointerof(ps))
        pi = LibNgtcp2::PktInfo.new
        buf = Bytes.new(LibNgtcp2::MAX_PMTUD_UDP_PAYLOAD_SIZE)
        n = LibNgtcp2.conn_write_connection_close(@conn, pointerof(ps).as(LibNgtcp2::Path*),
          LibNgtcp2::PKT_INFO_V1, pointerof(pi), buf, buf.size, cc, Quic.now)
        return unless n > 0
        begin
          @wire.send_datagram(buf[0, n], @remote)
        rescue IO::Error | ::Socket::Error
        end
      end

      private def finish(error : Quic::Error) : Nil
        return if @dead
        @dead = true
        @error = error
        @streams.each_value(&.connection_lost(error))
        @streams.clear
        @ready.clear
        @cids.each { |cid| @wire.retire_cid(cid) }
        @cids.clear
        @wire.forget(self)
        @@live.delete(self)
        @handshake.close
        @incoming_signal.close
        @streams_signal.close
        @wake.close
        release unless @flushing
      end

      # Free the native handles. Only once no `flush` frame is on a stack: a fiber parked in a
      # UDP send resumes inside the write loop, and must find `@dead` rather than a freed
      # `ngtcp2_conn`.
      private def release : Nil
        return if @released
        @released = true
        # The adapter's TLS callbacks reach the connection through this pointer; clear it
        # before the connection it names goes away.
        LibSSL.gori_ssl_set_ex_data(@ssl, 0, nil)
        LibNgtcp2.conn_del(@conn) unless @conn.null?
        LibNgtcp2Crypto.ossl_ctx_del(@ossl_ctx) unless @ossl_ctx.null?
        LibSSL.ssl_free(@ssl)
        @conn = Pointer(Void).null
        @ossl_ctx = Pointer(Void).null
      end

      # ---- callbacks ----------------------------------------------------------------------
      #
      # Each is a plain C function pointer, so it captures nothing and finds its connection
      # through `user_data`. A Crystal exception must never unwind through a C frame, so every
      # body is fenced: a raise becomes NGTCP2_ERR_CALLBACK_FAILURE, which ngtcp2 turns into an
      # ordinary connection error.

      protected def self.of(user_data : Void*) : Conn
        user_data.as(Conn)
      end

      protected def raw : LibNgtcp2::Conn
        @conn
      end

      protected def ssl : LibSSL::SSL
        @ssl
      end

      private GET_CONN = ->(ref : LibNgtcp2Crypto::ConnRef*) : Void* {
        Conn.of(ref.value.user_data).raw
      }

      private ON_RAND = ->(dest : UInt8*, len : LibC::SizeT, _ctx : Void*) : Nil {
        Random::Secure.random_bytes(Bytes.new(dest, len))
      }

      private ON_NEW_CID = ->(_conn : Void*, cid : LibNgtcp2::Cid*, token : UInt8*, cidlen : LibC::SizeT, user_data : Void*) : LibC::Int {
        begin
          cid.value.datalen = cidlen
          Random::Secure.random_bytes(cid.value.data.to_slice[0, cidlen])
          Random::Secure.random_bytes(Bytes.new(token, LibNgtcp2::STATELESS_RESET_TOKENLEN))
          Conn.of(user_data).adopt_cid(Quic.cid_bytes(cid.value))
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_REMOVE_CID = ->(_conn : Void*, cid : LibNgtcp2::Cid*, user_data : Void*) : LibC::Int {
        begin
          Conn.of(user_data).drop_cid(Quic.cid_bytes(cid.value))
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_HANDSHAKE_COMPLETED = ->(_conn : Void*, user_data : Void*) : LibC::Int {
        begin
          Conn.of(user_data).handshake_completed ? 0 : LibNgtcp2::ERR_CALLBACK_FAILURE
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_STREAM_DATA = ->(_conn : Void*, flags : UInt32, stream_id : Int64, _offset : UInt64, data : UInt8*, len : LibC::SizeT, user_data : Void*, _sud : Void*) : LibC::Int {
        begin
          Conn.of(user_data).stream_data(stream_id, Bytes.new(data, len), flags & LibNgtcp2::STREAM_DATA_FLAG_FIN != 0)
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_ACKED = ->(_conn : Void*, stream_id : Int64, offset : UInt64, len : UInt64, user_data : Void*, _sud : Void*) : LibC::Int {
        begin
          Conn.of(user_data).stream?(stream_id).try(&.acked(offset + len))
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_STREAM_OPEN = ->(_conn : Void*, stream_id : Int64, user_data : Void*) : LibC::Int {
        begin
          Conn.of(user_data).stream_opened(stream_id)
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_STREAM_CLOSE = ->(_conn : Void*, flags : UInt32, stream_id : Int64, code : UInt64, user_data : Void*, _sud : Void*) : LibC::Int {
        begin
          Conn.of(user_data).stream_closed(stream_id, flags & LibNgtcp2::STREAM_CLOSE_FLAG_APP_ERROR_CODE_SET != 0 ? code : nil)
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_STREAM_RESET = ->(_conn : Void*, stream_id : Int64, _final : UInt64, code : UInt64, user_data : Void*, _sud : Void*) : LibC::Int {
        begin
          Conn.of(user_data).stream?(stream_id).try(&.peer_reset(code))
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_STOP_SENDING = ->(_conn : Void*, stream_id : Int64, code : UInt64, user_data : Void*, _sud : Void*) : LibC::Int {
        begin
          Conn.of(user_data).stream?(stream_id).try(&.peer_stopped(code))
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_EXTEND_STREAM_DATA = ->(_conn : Void*, stream_id : Int64, _max : UInt64, user_data : Void*, _sud : Void*) : LibC::Int {
        begin
          Conn.of(user_data).stream_unblocked(stream_id)
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      private ON_EXTEND_STREAMS = ->(_conn : Void*, _max : UInt64, user_data : Void*) : LibC::Int {
        begin
          Conn.of(user_data).streams_extended
          0
        rescue
          LibNgtcp2::ERR_CALLBACK_FAILURE
        end
      }

      protected def stream?(id : Int64) : Stream?
        @streams[id]?
      end

      protected def adopt_cid(cid : Bytes) : Nil
        @cids << cid
        @wire.register_cid(cid, self)
      end

      protected def drop_cid(cid : Bytes) : Nil
        @cids.delete(cid)
        @wire.retire_cid(cid)
      end

      protected def handshake_completed : Bool
        LibSSL.ssl_get0_alpn_selected(@ssl, out proto, out len)
        chosen = len > 0 && !proto.null? ? String.new(proto, len) : nil
        @alpn = chosen
        # QUIC has no meaning without an application protocol (RFC 9001 §8.1), and a peer
        # that did not pick the one offered is not speaking HTTP/3.
        return false unless chosen == @expected_alpn
        @handshake_done = true
        select
        when @handshake.send(nil)
        else
        end
        true
      end

      protected def stream_data(id : Int64, data : Bytes, fin : Bool) : Nil
        stream = @streams[id]? || return
        stream.received(data, fin)
      end

      protected def stream_opened(id : Int64) : Nil
        stream = Stream.new(self, id, local: false)
        @streams[id] = stream
        @incoming << stream
        select
        when @incoming_signal.send(nil)
        else
        end
      end

      protected def stream_closed(id : Int64, code : UInt64?) : Nil
        stream = @streams.delete(id) || return
        stream.finished(code)
        # A stream the peer opened and finished frees a slot in the count it may hold open.
        unless stream.local?
          if stream.bidi?
            LibNgtcp2.conn_extend_max_streams_bidi(@conn, 1)
          else
            LibNgtcp2.conn_extend_max_streams_uni(@conn, 1)
          end
        end
      end

      protected def stream_unblocked(id : Int64) : Nil
        stream = @streams[id]? || return
        stream.blocked = false
        requeue(stream)
      end

      protected def streams_extended : Nil
        select
        when @streams_signal.send(nil)
        else
        end
      end

      # ---- the certificate callback (server) ------------------------------------------------

      # Arrange for `context` to ask each accepting connection for its certificate once the
      # ClientHello has named a host. QUIC encrypts the Initial packet, so there is no peeking
      # at the SNI before the handshake starts as the TCP listener does; OpenSSL's certificate
      # callback is the first point where the name is known and a leaf can still be chosen.
      def self.install_certificate_selector(context : OpenSSL::SSL::Context::Server) : Nil
        LibSSL.gori_ssl_ctx_set_cert_cb(context, ON_CERT, nil)
      end

      private ON_CERT = ->(ssl : LibSSL::SSL, _arg : Void*) : LibC::Int {
        begin
          ref = LibSSL.gori_ssl_get_ex_data(ssl, 0).as(LibNgtcp2Crypto::ConnRef*)
          !ref.null? && Conn.of(ref.value.user_data).choose_certificate(ssl) ? 1 : 0
        rescue
          0
        end
      }

      protected def choose_certificate(ssl : LibSSL::SSL) : Bool
        name = LibSSL.ssl_get_servername(ssl, LibSSL::TLSExt::NAMETYPE_host_name)
        @server_name = name.null? ? nil : String.new(name)
        handler = @on_client_hello || return false
        handler.call(@server_name, ssl)
      end
    end
  end
{% end %}
