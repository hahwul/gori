require "./h3_server"
require "socket"
require "./sink"
require "./tls/tunnel"
require "./head_rewriter"
require "./extractor"
require "../interceptor"
require "../host_overrides"
require "./socket_tuning"
require "./conn/client_conn"
require "../settings"
require "../bind_address"
require "log"
require "./tls/client_hello"
require "./pump"
require "./upstream"
require "./prefix_io"
require "./orig_dst"
require "./h2/frame"

module Gori::Proxy
  # The listening proxy. Accepts client connections and spawns one ClientConn
  # fiber per connection. TLS interception is injected as an optional Tls::Tunnel
  # (nil => HTTPS CONNECT requests are blind-tunnelled).
  class Server
    getter host : String
    getter port : Int32
    getter requested_port : Int32

    # Ceiling on simultaneously-handled client connections. A connection flood or
    # many slow/keep-alive clients otherwise spawns unbounded fibers (each with a
    # stack + capture buffers + possibly blocked on the store writer), which can
    # exhaust memory. Past the cap, accept() simply pauses — the kernel's TCP
    # backlog applies natural backpressure instead.
    MAX_CONNECTIONS = 2048

    private record Listener, socket : TCPServer, stopped : Channel(Nil) do
      def close : Nil
        stopped.close
        socket.close rescue nil
      end
    end

    # A TRANSPARENT server serves clients that believe they are talking to the origin: there is
    # no CONNECT and no absolute-form target, so the destination is derived per connection (Host
    # header for cleartext, TLS SNI for HTTPS). `target_port` is the upstream port to use when
    # the derived host names none — see Settings::Listener for why it is configured rather than
    # read off the socket.
    getter? transparent : Bool

    # A REVERSE server serves clients that believe they are talking to the origin, like a
    # transparent one — but the origin is DECLARED, not derived. `origin` is {scheme, host,
    # port} from the listener's configuration, so there is no Host header to trust, no SNI to
    # read, and none of the derivation failure modes those two carry. Nil for every other mode.
    getter origin : {String, String, Int32}?

    # Rewrite the forwarded `Host` header to the declared origin's authority. OFF by default,
    # and that is a P7 decision rather than a convenience one: the client's bytes go upstream
    # byte-exact unless the operator declares otherwise. A conventional reverse proxy does this
    # implicitly; doing it implicitly here would mutate operator-supplied bytes on the live
    # path, which is the one thing the provenance rule forbids.
    getter? rewrite_host : Bool

    # A SOCKS5 listener (RFC 1928): the client NAMES its destination in a handshake and gori
    # MITMs what follows. Mutually exclusive with `transparent`/`origin` — `Settings::Listener`
    # carries one mode string, and `serve_connection` branches on the four in order.
    getter? socks5 : Bool

    # Where this listener captures to. Also the key its live WebSocket relays are registered
    # under (`WS::Live`), so an injector names the project's sockets and no other's.
    getter sink : FlowSink

    def initialize(@host : String, @port : Int32, @sink : FlowSink, @tls : Tls::Tunnel? = nil,
                   @rewriter : HeadRewriter? = nil, @interceptor : Gori::Interceptor? = nil,
                   @host_overrides : Gori::HostOverrides? = nil,
                   max_connections : Int32 = MAX_CONNECTIONS,
                   @transparent : Bool = false, @target_port : Int32 = 0,
                   @origin : {String, String, Int32}? = nil, @rewrite_host : Bool = false,
                   @extractor : ResponseExtract? = nil, @socks5 : Bool = false,
                   @http3 : Bool = false)
      @requested_port = @port
      @listener = nil.as(Listener?)
      @slots = Channel(Nil).new(max_connections) # counting semaphore: send=acquire, receive=release
      # Per-LISTENER, not per-process: two transparent listeners on one host can legitimately get
      # different answers (one behind a redirect rule, one dialled directly), and folding them
      # into one class-level latch would silence the second one's line.
      @socket_dst_logged = false
      @derived_dst_logged = false
      @missing_h2c_dst_logged = false
      # Refusal sentences this listener has already written to `gori.log`. The FLOW is the record
      # an operator reads; this bounds the log against a client that reconnects forever.
      @socks5_logged = Set(String).new
      # Destinations this listener has already told the operator it is relaying blind because
      # `network.tls_passthrough` lists them (see `note_passthrough_blackout`). Per LISTENER and
      # not per connection — `Proxy::Server` serves every connection this listener accepts, each
      # in its own fiber, so anything that is a fact about ONE connection may not live here.
      # This is a fact about the CONFIGURATION, which is why it may.
      @passthrough_noted = Set(String).new
      # Accepted client sockets whose connection fiber is still running, so `stop` can end
      # them. Added on the accept fiber BEFORE the spawn (a connection whose fiber has not run
      # yet is still live), removed in that fiber's `ensure`.
      @clients = Set(TCPSocket).new
    end

    # How many distinct SOCKS5 refusal sentences one listener writes to `gori.log`. Same shape
    # and the same reason as `ClientConn::COMPRESSED_SKIP_LOG_CAP`: the vocabulary is small and
    # bounded, and a client cycling through it must not grow the set for the process's life.
    SOCKS5_LOG_CAP = 8

    # How many distinct destinations one listener will announce as a passthrough blackout, in
    # `gori.log` and as a flow. Same shape and the same reason as `SOCKS5_LOG_CAP` above: the
    # list is the operator's and is small, and a client cycling through ports must not grow the
    # set for the process's life.
    PASSTHROUGH_NOTE_CAP = 16

    # How long a SOCKS5 connection to a `network.tls_passthrough` host may stay SILENT before
    # the listener stops waiting for a first byte to route on and relays it byte-exact.
    #
    # The number buys back the capture the setting's name promises it would not cost. Matching
    # the list before any peek made `tls_passthrough` a whole-protocol blackout — plaintext
    # `http://` to a listed host was relayed with no flow and no advisory — and never looking at
    # the clock made a server-speaks-first peer (SMTP/IMAP/POP3/MySQL, and `ssh -D`, which is
    # what most people point at this listener) wait out the 30 s client read timeout with the
    # origin never dialled. A deadline answers both: bytes inside it route exactly as they
    # always did, and silence past it is the one shape that cannot be routed on at all.
    #
    # A SECOND is far past what the client-speaks-first side needs and far short of what the
    # other side was paying. A client that has a request in hand writes it the instant the grant
    # lands — it opened the tunnel BECAUSE it had one — so the wait it has to beat is its own
    # scheduling plus one RTT, not a think time. And the cost is paid only by a connection to a
    # host the operator has already asked gori not to look inside.
    PASSTHROUGH_PEEK_WAIT = 1.second

    # How many ports past the requested one to probe before giving up to ephemeral.
    FALLBACK_TRIES = 16

    # Binds and starts the accept loop in its own fiber. Returns once listening.
    # With `fallback`, a taken port falls back to the next few ports then an
    # ephemeral one, so a second gori instance binds its own port instead of
    # failing (the caller reports the resolved `port`).
    def start(fallback : Bool = false) : Nil
      start_listener(bind_listener(fallback))
    end

    private def start_listener(server : TCPServer) : Nil
      @port = server.local_address.port # resolve ephemeral (port 0) to the real one
      listener = Listener.new(server, Channel(Nil).new)
      @listener = listener
      Upstream.register_listener(server)
      begin
        start_quic
      rescue ex
        # A listener asked to answer HTTP/3 that cannot is a listener that failed: TCP alone
        # would look like it worked while every QUIC client went straight past it.
        @listener = nil
        listener.close
        raise Gori::Error.new("udp #{BindAddress.authority(@host, @port)} could not be bound for HTTP/3: #{ex.message}")
      end
      spawn(name: "gori-proxy-accept") { accept_loop(listener) }
    end

    # Whether this listener also answers HTTP/3 on the UDP port of the same number (#825).
    getter? http3 : Bool

    # The QUIC half, when `http3` is set: bound AFTER the TCP socket so an ephemeral port is
    # already resolved, and to the same number, because that is the port an `Alt-Svc: h3=":N"`
    # and a redirect rule both name.
    private def start_quic : Nil
      {% unless flag?(:without_http3) %}
        tls = @tls
        return unless @http3 && tls
        quic = H3Server.new(@host, @port, @sink, tls, rewriter: @rewriter, interceptor: @interceptor,
          host_overrides: @host_overrides, extractor: @extractor, target_port: @target_port,
          origin: @origin)
        quic.start
        @quic = quic
      {% end %}
    end

    private def stop_quic : Nil
      {% unless flag?(:without_http3) %}
        @quic.try(&.stop)
        @quic = nil
      {% end %}
    end

    # Whether the QUIC half is up, and how many connections it holds.
    def http3_listening? : Bool
      {% if flag?(:without_http3) %}
        false
      {% else %}
        !!@quic.try(&.listening?)
      {% end %}
    end

    {% unless flag?(:without_http3) %}
      @quic : H3Server?
    {% end %}

    private def bind_listener(fallback : Bool) : TCPServer
      return open_listener(@host, @port) unless fallback && @port > 0
      candidates = [@port]
      (1..FALLBACK_TRIES).each { |i| candidates << @port + i if @port + i <= 65535 }
      candidates << 0 # ephemeral last resort (the OS picks any free port)
      last_err = nil.as(Exception?)
      candidates.each do |p|
        return open_listener(@host, p)
      rescue ex : Socket::BindError
        last_err = ex # port taken — try the next candidate
      end
      raise last_err || Gori::Error.new("could not bind #{@host}")
    end

    private def open_listener(host : String, port : Int32) : TCPServer
      {% if flag?(:win32) %}
        return open_dual_stack_listener(port) if host.includes?(':') && BindAddress.wildcard?(host)
      {% end %}
      TCPServer.new(host, port)
    end

    {% if flag?(:win32) %}
      # Windows starts IPv6 sockets in IPv6-only mode. Set the option before bind so
      # an explicit IPv6 wildcard can accept clients from either family.
      private def open_dual_stack_listener(port : Int32) : TCPServer
        socket = TCPServer.new(Socket::Family::INET6)
        ipv6_only = 0
        result = LibC.setsockopt(socket.fd, LibC::IPPROTO_IPV6, LibC::IPV6_V6ONLY,
          pointerof(ipv6_only).as(UInt8*), sizeof(Int32))
        raise Socket::Error.from_wsa_error("setsockopt IPV6_V6ONLY") if result == LibC::SOCKET_ERROR

        socket.reuse_address = true
        socket.bind(Socket::IPAddress.new("::", port))
        socket.listen
        socket
      rescue ex
        socket.try(&.close) rescue nil
        raise ex
      end
    {% end %}

    # Stops accepting and, unless `drop_clients` is false, ends every connection already
    # accepted. Without that, a browser's keep-alive / h2 connection kept being proxied,
    # recorded, rewritten and intercepted after capture-off, and after a project switch it kept
    # running in the OLD session's fibers — its rules, its scope, its closed store.
    #
    # `shutdown(2)` on the raw socket, never `close`. A connection fiber may be inside OpenSSL
    # on this very socket (the TLS client leg wraps it), and closing the fd under it is the
    # SIGSEGV shape `tunnel.cr`'s `sync_close` comment records. A shutdown leaves the fd and
    # OpenSSL's state alone: the parked read sees EOF and the write side raises EPIPE, so each
    # fiber tears down through its own path (ClientConn's close, the pumps' cross-close). The
    # stdlib call goes through the socket's fd lock, so a socket the fiber already closed raises
    # (rescued) instead of shutting a reused fd number down.
    #
    # `drop_clients: false` is the listener reconcile's "in-flight connections finish under
    # the configuration they were accepted with" (`Session#reconcile_listeners!`); `rebind`
    # never comes here at all.
    def stop(drop_clients : Bool = true) : Nil
      listener = @listener
      @listener = nil
      listener.try(&.close)
      # QUIC connections always end with their listener, `drop_clients` or not: they all live
      # on its one UDP socket, so there is no "stop accepting and let the accepted finish".
      stop_quic
      return unless drop_clients
      @clients.each do |client|
        client.gori_proxy_stop_signal.close
        SocketTuning.shutdown(client)
        client.gori_proxy_upstream.try { |upstream| SocketTuning.shutdown(upstream) }
      end
    end

    # Move only the accept socket; accepted connections keep running. Bind first
    # where possible. A same-port address change can overlap our own socket (for
    # example loopback → wildcard), so release it and restore the old bind on failure.
    def rebind(host : String, port : Int32) : Nil
      unless listener = @listener
        @host = host
        @port = port
        @requested_port = port
        return
      end
      if host == @host && port == @port && port != 0
        @requested_port = port
        return
      end
      move_listener(listener, host, port)
      @requested_port = port
    end

    private def move_listener(listener : Listener, host : String, port : Int32) : Nil
      old_host, old_port = @host, @port
      begin
        new_server = replacement_socket(listener, host, port)
        listener.close
        stop_quic
        @host = host
        start_listener(new_server)
      rescue ex
        # A failure before releasing the old socket needs no recovery. After release,
        # restore both the metadata and the TCP/QUIC listeners before reporting failure.
        if listener.stopped.closed?
          @listener = nil
          stop_quic
          @host, @port = old_host, old_port
          begin
            start_listener(open_listener(@host, @port))
          rescue error
            raise Gori::Error.new("rebind failed: #{ex.message}; restoring #{BindAddress.authority(@host, @port)} failed: #{error.message}")
          end
        end
        raise ex
      end
    end

    private def replacement_socket(listener : Listener, host : String, port : Int32) : TCPServer
      open_listener(host, port)
    rescue ex : Socket::BindError
      raise ex unless port == @port
      listener.close
      open_listener(host, port)
    end

    # Port zero is satisfied by the OS-assigned port, until the requested bind changes.
    # Comparing only the actual port makes unrelated settings saves move this listener.
    def matches_bind?(host : String, port : Int32) : Bool
      host == @host && port == @requested_port && (port == 0 || port == @port)
    end

    def listening? : Bool
      !@listener.nil?
    end

    def active_clients? : Bool
      !@clients.empty?
    end

    private def accept_loop(listener : Listener) : Nil
      loop do
        # Wait for capacity before taking a socket out of the backlog. Stop and rebind
        # can wake this wait even when all connection slots are still occupied.
        select
        when listener.stopped.receive?
          break
        when @slots.send(nil)
        end
        client = accept_client(listener)
        if client.nil? || listener.stopped.closed?
          client.try(&.close) rescue nil
          @slots.receive
          break
        end
        # Hand the socket to a per-connection method so the spawned fiber closes
        # over that method's `client` PARAMETER (a fresh binding per call), NOT
        # the `client` loop variable. The loop variable is reassigned by the next
        # `accept?`; under a burst of simultaneous connections (a browser opening
        # its parallel sockets) the next accept returns from the backlog before
        # the spawned fiber is scheduled, so a `spawn do … client … end` block
        # here would capture the LATER socket — multiple fibers racing one socket
        # while the earlier connections are abandoned and reset. (P-correctness.)
        serve_connection(client)
      end
    end

    private def accept_client(listener : Listener) : TCPSocket?
      until listener.stopped.closed?
        begin
          return listener.socket.accept?
        rescue IO::Error
          # A transient accept error (such as EMFILE or ECONNABORTED) must leave the
          # listener running. Back off so persistent errors cannot spin the scheduler.
          sleep 10.milliseconds
        end
      end
    end

    private def serve_connection(client : TCPSocket) : Nil
      @clients << client
      # Socket setup + handling run INSIDE the fiber so a hostile peer that RSTs
      # between accept and setsockopt can't raise on the accept loop itself
      # (which would silently stop the whole proxy); the `ensure` frees the slot.
      spawn do
        client.sync = true # immediate writes (P6)
        client.tcp_nodelay = true
        # Baseline read/write timeout (defeats silent slowloris + RUDY on the client leg) and
        # keepalive (reaps a dead peer on a later relaxed tunnel). ClientConn re-arms per request
        # and relaxes both on entering a WS/SSE/CONNECT/h2 tunnel.
        SocketTuning.enable_keepalive(client)
        SocketTuning.arm(client, SocketTuning::CLIENT_IO_TIMEOUT)
        # The concrete address this client reached us on. Under a wildcard bind
        # (0.0.0.0 / ::) it's the LAN/interface IP the device connected through —
        # the signal that lets addresses_self?/loops_to_self? recognise a Host that
        # names that IP as the proxy itself (self-page + loop refusal). Best-effort:
        # a peer that RST'd between accept and here makes local_address raise, which
        # the rescue below turns into a clean close.
        local_host = (client.local_address.address rescue nil)
        if @socks5
          serve_socks5(client, local_host)
        elsif org = @origin
          serve_reverse(client, org)
        elsif @transparent
          serve_transparent(client)
        else
          # `Cleartext`: the client reached this listener without a TLS handshake, so no ALPN
          # offer was ever carried and gori has no h2c of its own to offer instead (#731).
          ClientConn.new(client, "http", @sink, @tls, rewriter: @rewriter, interceptor: @interceptor,
            host_overrides: @host_overrides, self_addr: {@host, @port}, local_host: local_host,
            extractor: @extractor, h2_offer: H2Offer::Cleartext, client_tls: false).run
        end
      rescue
        # Setup (setsockopt) can raise if the peer RST'd between accept and here;
        # ClientConn never took ownership, so close the accepted fd ourselves or
        # it leaks. (ClientConn#run closes its own @io and doesn't raise out, so
        # this only fires for pre-run setup failures.)
        client.close rescue nil
      ensure
        @clients.delete(client)
        @slots.receive # release the slot (even on error) so a new connection can be accepted
      end
    end

    # A reverse connection. Routed on the same first-byte discriminator as the transparent and
    # CONNECT paths, so one reverse listener serves a cleartext client and a TLS one without the
    # operator declaring which they will send.
    #
    # `self_addr:` IS passed here, and that is the one place reverse deliberately parts company
    # with transparent (`serve_transparent` below omits it). Both guards it arms behave
    # correctly for a declared origin:
    #
    #   - The self-PAGE cannot fire, because no `tls:` is passed and the guard at
    #     `client_conn.cr:188` requires one. That is the same outcome transparent gets, for the
    #     same reason — an origin-form request here means the client thinks it reached the
    #     origin, not gori.
    #   - The self-LOOP refusal SHOULD fire. Transparent can do without it (its destination
    #     comes from the client, so a loop needs an odd client); a reverse origin is
    #     configuration, so `Settings.listener_error` refuses the loop at save time and this is
    #     the backstop for what a save-time string comparison cannot see — a hostname that
    #     resolves to our own port, or a host override added after the save.
    #
    # SCOPE. Layer 2 (Sandbox + EXCLUDE) applies unchanged and is not optional: `@interceptor`
    # is threaded in, so `ClientConn#handle_request`'s `sandbox_blocks?` gate runs per request
    # exactly as it does for the forward proxy, and `serve_reverse_tls` adds the same
    # pre-handshake host gate the CONNECT and transparent paths use.
    #
    # Layer 1 (include) is INHERITED UNCHANGED, and that is a decision rather than an
    # oversight. "The operator configured this listener to point here" is a strong Layer-1
    # argument — but only on a surface where Layer 1 AUTHORISES AN OUTBOUND SEND gori
    # originates (the Repeater, fuzz, discover). A reverse listener originates nothing: it
    # forwards a request a client made, and on the capture path Layer 1 is a LENS over what
    # was captured, not a gate on what may be sent. There is no send here to authorise, so the
    # argument has nothing to attach to, and giving this listener its own Layer-1 answer would
    # only make the History lens treat identical traffic differently depending on which socket
    # it arrived through.
    private def serve_reverse(client : TCPSocket, origin : {String, String, Int32}) : Nil
      scheme, host, port = origin
      first, stream = route_prefix(client, peek_first(client, scheme, host, port))
      if first && !first.empty? && first[0] == Tls::ClientHello::RECORD_HANDSHAKE
        return serve_reverse_tls(client, stream, origin)
      end
      # h2c prior knowledge (#737). A reverse listener IS the origin — the authority is
      # declared, not derived — so RFC 9113 §3.4 is as well defined here as it is for gori's own
      # h2c senders, and none of the `:authority` routing the forward proxy would need applies.
      # Only for a CLEARTEXT origin: `serve_h2c`'s relay dials the origin in the clear, so an
      # `https` origin would need an h2-over-TLS leg that does not exist on this path.
      if h2c_preface?(first)
        unless scheme == "http"
          ::Log.warn do
            "reverse listener #{BindAddress.authority(@host, @port)}: refused an HTTP/2 " \
            "prior-knowledge connection — the declared origin #{scheme}://#{host}:#{port} is " \
            "TLS, and gori's h2c relay dials the origin in the clear. Declare an http:// " \
            "origin to serve h2c here"
          end
          return close_client(client)
        end
        return serve_h2c(client, stream, host, port, origin_dst: nil)
      end
      # `Cleartext` describes the CLIENT leg, which is this listener's own socket and carried no
      # TLS handshake. `scheme` here is the declared ORIGIN's, and an https origin does not give
      # this client an ALPN offer it never received — the TLS-terminating half of the same
      # listener is `serve_reverse_tls`, and it stamps what its handshake actually observed.
      ClientConn.new(stream, scheme, @sink,
        fixed_host: host, fixed_port: port, listener_pinned: true, tls_upstream: scheme == "https",
        rewriter: @rewriter, interceptor: @interceptor, host_overrides: @host_overrides,
        self_addr: {@host, @port}, rewrite_fixed_host: @rewrite_host, extractor: @extractor,
        h2_offer: H2Offer::Cleartext, client_tls: false).run
    end

    # TLS terminated by a reverse listener. The leaf is minted for the CONFIGURED origin host,
    # never for the client's SNI — that is the whole point of the mode, and preferring SNI here
    # would quietly reintroduce the derivation this mode exists to remove (a client offering a
    # name we do not forward to would get a certificate for a host gori never contacts).
    # Practically it means the client must reach this socket under the origin's name, which is
    # the ordinary reverse-proxy arrangement: a hosts entry, or a DNS record, pointing at it.
    #
    # From `intercept` onward this is byte-for-byte the CONNECT path, so ALPN reflection and
    # capture behave identically. Every DROP path closes the client socket explicitly, for the
    # reason spelled out on `serve_pinned_tls`.
    private def serve_reverse_tls(client : TCPSocket, stream : IO,
                                  origin : {String, String, Int32}) : Nil
      scheme, host, port = origin
      tls = @tls
      return close_client(client) unless tls
      # Same pre-handshake sandbox gate as the transparent and CONNECT paths. The host is
      # configured rather than derived, so this can only fire on a listener the operator
      # pointed at a host their own sandbox excludes — but Layer 2 is the layer that must be
      # identical on every surface, so it is applied here exactly as everywhere else.
      return close_client(client) if (ic = @interceptor) && ic.sandbox_blocks_connect?(host, port)
      # `stream` and not `client`: on the common path `peek` consumed nothing and the two ARE
      # the same socket, with the ClientHello still in its buffer for OpenSSL to read. They
      # differ only when `route_prefix` had to READ the second record byte to answer
      # `record_start?` — then `stream` is the `PrefixIO` replaying it, and handing the bare
      # socket on here would hand OpenSSL a ClientHello with its first bytes missing.
      tls.intercept(host, port, stream, @sink, tls_upstream: scheme == "https",
        rewrite_host: @rewrite_host)
    end

    # Does this connection open with the HTTP/2 client preface? `H2::Frame.preface_prefix?` is
    # the one home for the test and carries the reasoning; #755 moved it there because the
    # CONNECT path needs the same answer and used to guess it from one byte.
    #
    # What belongs to the LISTENER is that `peek` CONSUMES NOTHING, which is what keeps this
    # routing byte-exact: a false answer leaves the socket untouched for `ClientConn`, and a true
    # one leaves the whole 24-octet preface in the buffer for `Frame.read_preface` to read. That
    # is why neither listener needs a `PrefixIO` here, and it is the one way this differs from
    # the CONNECT site, which peeks by READING and therefore has to push what it read back.
    private def h2c_preface?(peeked : Bytes?) : Bool
      H2::Frame.preface_prefix?(peeked)
    end

    # Serve an h2c prior-knowledge connection that arrived DIRECTLY on a listener (#737).
    #
    # The relay itself is `ClientConn`'s — see `ClientConn#serve_h2c_prior_knowledge` at the
    # foot of this file for why the entry point is spelled there and not here. What belongs to
    # the LISTENER is which gates apply, and they are not the CONNECT path's:
    #
    #   * `http2_disabled?` — applies, verbatim. The client committed to HTTP/2 by sending the
    #     preface, so there is nothing to downgrade to; relaying anyway would make "force
    #     HTTP/1.1" quietly untrue on this socket, which is worse than a visible refusal.
    #   * the SANDBOX — the host gate (`sandbox_blocks_host?`), which is what this listener's
    #     own TLS branch already applies (`serve_reverse_tls`, `serve_pinned_tls`), NOT
    #     `handle_connect`'s blanket "sandbox on ⇒ refuse the tunnel". Two reasons, and neither
    #     depends on how the CONNECT-path gate is settled elsewhere. First, `H2::StreamGate`
    #     has carried a hard PER-STREAM sandbox gate since #492 step 4, so the h2 relay is not
    #     the ungated path the blanket refusal was written against. Second, h2-over-TLS on
    #     THESE listeners already runs behind exactly this host gate and nothing more — an
    #     ALPN-negotiated h2 stream on the same reverse listener reaches `relay_h2` with only
    #     the pre-handshake host test in front of it — so h2c here is precisely as gated as the
    #     h2 the listener serves today, and no new hole is opened.
    #   * the rule gates — none: the relay runs every rule kind (#1628, #1635), so nothing is
    #     left for `h2c_refusal` to refuse but the setting answered above.
    #
    # Every refusal CLOSES the socket. Nothing else will: ownership never passes to a
    # `ClientConn#run` on this path, and the accept fiber's rescue only covers pre-run setup —
    # the same reasoning `serve_pinned_tls` spells out.
    private def serve_h2c(client : TCPSocket, stream : IO, host : String, port : Int32,
                          origin_dst : {String, Int32}?) : Nil
      if Settings.http2_disabled?
        ::Log.warn do
          "listener #{BindAddress.authority(@host, @port)}: refused an HTTP/2 prior-knowledge " \
          "connection to #{host}:#{port} because HTTP/2 is switched off (settings " \
          "network.http2) — the client already sent the preface, so there is nothing to " \
          "downgrade to HTTP/1.1"
        end
        return close_client(client)
      end
      return close_client(client) if (ic = @interceptor) && ic.sandbox_blocks_connect?(host, port)
      # Built for its four lenses and its dial: `origin_dst` is what arms `dial_pin`, so a
      # transparent h2c connection is dialled at the address the kernel named, exactly as the
      # cleartext and TLS branches are (#529).
      # `Cleartext` for the same reason as the branches above — and the h1 preface refusal that
      # reads it is unreachable from here anyway (this ClientConn serves h2c prior knowledge and
      # never enters the HTTP/1.1 loop), so it is the honest observation, not a placeholder.
      conn = ClientConn.new(stream, "http", @sink, rewriter: @rewriter, interceptor: @interceptor,
        host_overrides: @host_overrides, origin_dst: origin_dst, extractor: @extractor,
        h2_offer: H2Offer::Cleartext, client_tls: false)
      begin
        # `stream` carries the preface — all 24 octets of it, whether they were still in the
        # socket's own buffer or `route_prefix` had to read the first four to tell `"PRI "` from
        # `POST`. `close_client` still closes the SOCKET, which is what owns the fd.
        conn.serve_h2c_prior_knowledge(host, port, stream)
      ensure
        close_client(client)
      end
    end

    # A transparent connection. Route on the first byte, the same discriminator the CONNECT path
    # uses: 0x16 is a TLS ClientHello, anything else is cleartext HTTP.
    #
    # No `self_addr:` and no `tls:` are passed to ClientConn on the cleartext branch, and that is
    # deliberate. Those two arm the self-page and self-loop guards, which exist for a client
    # talking TO gori — but here an origin-form request means the client thinks it is talking to
    # the ORIGIN, which is exactly the shape those guards would misread. Without them,
    # `resolve_forward` already resolves origin-form from the Host header, which IS transparent
    # forwarding; nothing further is needed for cleartext.
    # A SOCKS5 listener (RFC 1928). The client NAMES its destination in a handshake and gori
    # MITMs what follows — the mode for a client that can be pointed at a proxy but not at an
    # HTTP one (`ALL_PROXY=socks5://…`, a runtime whose only proxy setting is SOCKS).
    #
    # After the handshake this is the transparent path with a better answer: the destination
    # arrived DECLARED, so nothing downstream has to recover it from an SNI or a `Host` header,
    # and `client.peek` still routes the first byte the way both other listeners do (the
    # handshake read exactly its own bytes, and any the client sent ahead stay buffered on the
    # same socket).
    #
    # THE GUARDS ARE HERE AND NOT INHERITED. `serve_transparent` deliberately carries no
    # self-loop test — the kernel's `OrigDst` already refuses its own address, and nothing else
    # chooses that destination. SOCKS5 hands the choice to the client, which is the CONNECT
    # threat model, so it gets the CONNECT answer: both gates run before `succeeded` goes back,
    # and each refusal is a reply code the client can report rather than a dropped connection.
    private def serve_socks5(client : TCPSocket, local_host : String?) : Nil
      bind = (client.local_address rescue nil)
      # A LOCAL, and it has to be: one `Proxy::Server` serves every connection this listener
      # accepts, each in its own fiber, so a per-connection fact kept on the object would be
      # read back by whichever connection asked next.
      result = Socks5.negotiate(client, bind)
      if target = result.target
        return unless socks5_allowed?(client, target, bind, local_host)
        Socks5.grant(client, bind)
        serve_socks5_target(client, target, local_host)
      elsif result.timed_out?
        # A client that connected and said NOTHING while still holding the socket — the #755
        # shape, and this listener is one more place it can land (a peer waiting for a banner
        # it will never get, a speculative connection). Nothing was named, so there is nothing
        # to name it by. `Socks5.negotiate` decides this and not a rescue here: a timeout PAST
        # the greeting is a client that did speak, and the two used to arrive here as the same
        # `IO::TimeoutError` and be filed as this one.
        ClientConn.record_silent_client(@sink, "http", "", 0, client_tls: false)
        close_client(client)
      else
        # A connection that closed WITHOUT SAYING ANYTHING is not recorded, and this is the one
        # refusal that is not: a bare connect-and-close is a port scan, a health check or a
        # speculative preconnect, and the other three listener modes record nothing for it
        # either. Left in, it was one flow and one log line per TCP connection — measured at 50
        # flows for 50 connects — which fills the project with rows about nobody and drowns the
        # History the tool exists to produce. Every refusal where the client actually said
        # something is still on the record: that is a client doing something worth seeing.
        socks5_refused(client, result.refusal, record: !result.silent?)
      end
    end

    # The two gates a SOCKS5 CONNECT must pass, answered in the protocol's own terms. Both
    # exist on the forward-proxy CONNECT path for the same reason (client_conn.cr) — this is
    # the only other listener where the client, not the operator and not the kernel, decides
    # where gori dials.
    private def socks5_allowed?(client : TCPSocket, target : Socks5::Target,
                                bind : Socket::IPAddress?, local_host : String?) : Bool
      if serves_target?(target, local_host)
        Socks5.refuse(client, Socks5::REP_NOT_ALLOWED, bind)
        socks5_refused(client, "the request named a socket gori is serving " \
                               "(#{BindAddress.authority(target.host, target.port)}), which would " \
                               "dial this proxy through itself", target)
        return false
      end
      if (ic = @interceptor) && ic.sandbox_blocks_connect?(target.host, target.port)
        Socks5.refuse(client, Socks5::REP_NOT_ALLOWED, bind)
        socks5_refused(client, "the Sandbox excludes #{target.host} — no connection was made", target)
        return false
      end
      true
    end

    # Would dialling this target land on a socket gori is serving? Asked of a destination the
    # CLIENT chose, which is what makes it worth asking at all — the transparent listener's
    # comes from the kernel and the reverse listener's from the config.
    #
    # `Upstream.loops_to_self?` for THIS listener, because it resolves host overrides first: an
    # override pointing back here is a loop the raw name does not show. Then the same question
    # for every OTHER socket gori serves — the primary forward-proxy bind and each configured
    # listener — because a SOCKS5 client can name a sibling, which no per-listener test sees.
    #
    # `Upstream.addresses_self?` and NOT `Settings`' bind-coexistence test. That one answers
    # "could these two sockets bind beside each other", where a wildcard matches every address
    # of its family — right for validating config, catastrophic here: under the documented
    # `bind_host: 0.0.0.0` setup it made EVERY host on gori's own port look like gori, so a
    # SOCKS5 CONNECT to any ordinary `:8080` target was refused with a flow claiming the client
    # had named gori itself. `addresses_self?` requires the TARGET to be loopback, unspecified
    # or the bind address, which is the question actually being asked.
    private def serves_target?(target : Socks5::Target, local_host : String?) : Bool
      return true if Upstream.loops_to_self?(target.host, target.port, @host_overrides,
                       {@host, @port}, local_host)
      addrs = [{Settings.effective_bind_host, Settings.effective_bind_port}]
      Settings.listeners.each { |l| addrs << {l.host, l.port} }
      addrs.any? { |(h, p)| Upstream.addresses_self?(target.host, target.port, {h, p}, local_host) }
    end

    # Route the granted connection on its first byte, exactly as the transparent listener does.
    private def serve_socks5_target(client : TCPSocket, target : Socks5::Target,
                                    local_host : String?) : Nil
      # `network.tls_passthrough` decides HOW LONG this listener waits for the client's first
      # byte. It does NOT decide whether to look at one, and the difference is the whole of this
      # branch.
      #
      # Matching the list ahead of the peek and relaying on the match fixed a real hang and
      # opened a silent hole. The hang: the peek waits for the CLIENT, and SMTP, IMAP, POP3,
      # MySQL and SSH are SERVER-speaks-first, so the client sits waiting for a banner while
      # both peers burn the 30 s client read timeout with the origin never dialled at all —
      # `socks5.cr` says in its own comments that `ssh -D` is what most people point at this
      # listener. The hole: a relay decided before any client byte cannot tell a ClientHello
      # from `GET / HTTP/1.1`, so plaintext `http://` to a listed host was piped through
      # byte-for-byte with no flow, no advisory and nothing in History to say a request had
      # happened. The setting is called `tls_passthrough`, the UI and the help describe TLS
      # hosts, and an operator who listed `internal.corp` to dodge a pinned app lost every
      # cleartext capture for it — "nothing came" and "nobody looked" reading the same (P4).
      #
      # A DEADLINE separates the two. Bytes inside it route exactly as they did before the list
      # was ever consulted: cleartext goes to `ClientConn` and is captured, and a ClientHello
      # reaches `serve_pinned_tls`, which asks the list for itself and relays there — the one
      # place it was ever asked and the one place a `tls_passthrough` decision can be made about
      # actual TLS. Silence past it is the only shape that cannot be routed on at all, so that
      # is the one the list gets to answer.
      #
      # HOSTS NOT ON THE LIST ARE UNTOUCHED — same peek, same 30 s, same `record_silent_client`
      # flow. The capture bargain there ("a client that says nothing is still worth a row") is
      # not this defect's to renegotiate.
      passthrough = Settings.tls_passthrough?(target.host)
      # `peek_first`, the REVERSE listener's peek, and not `peek_transparent_first`: both record
      # the #755 silent-client flow, but the transparent one RECOVERS the destination it files
      # under (`OrigDst` answers nil here, so it would invent `""`:80) while this one is handed
      # the destination that was declared — which on this listener is the client's own CONNECT.
      # It re-raises after recording, so the timeout still ends the connection.
      silent = "completed a SOCKS5 handshake for " \
               "#{BindAddress.authority(target.host, target.port)} and then sent zero bytes"
      peeked =
        if passthrough
          peek_passthrough_first(client)
        else
          peek_first(client, "http", target.host, target.port, opened: silent)
        end
      if passthrough && peeked.nil?
        # Nothing arrived inside the deadline, so there is no byte to route on and the listed
        # host gets the answer the list is for. `peek` consumed nothing, so the relay starts at
        # the same offset a MITM would have.
        #
        # No `pin:`, unlike the transparent listener's call: there the passthrough LIST is
        # matched on the SNI name while the DIAL goes to the address the kernel named (#529).
        # Here the client named the destination itself, so the name matched and the name dialled
        # are the same thing and a pin would be a second copy of it.
        note_passthrough_blackout(target)
        return close_client(client) if passthrough_refused?(target.host, target.port)
        return if relay_passthrough(target.host, target.port, client, client)
        # The origin was unreachable, so nothing was relayed and nothing was consumed. Fall back
        # to the ordinary wait rather than dropping — `serve_pinned_tls`'s reasoning, one branch
        # over: the operator asked not to decode this host, not to lose the connection, and a
        # client that turns out to have been merely slow is still captured.
        peeked = peek_first(client, "http", target.host, target.port, opened: silent)
      end
      first, stream = route_prefix(client, peeked)
      # The TWO-byte ClientHello test (#755), not the one-byte one the other two listeners use:
      # a SOCKS5 listener is where a non-HTTP protocol is most likely to arrive — `ssh -D` is
      # what most people point at one — and feeding an SSH banner into an OpenSSL server
      # handshake because its first octet happened to be 0x16 helps nobody.
      dst = {target.host, target.port}
      if first && Tls::ClientHello.record_start?(first)
        # `declared_name` — the half of #529 this listener answers differently from the
        # transparent one. There the `{host, port}` comes from the KERNEL and is an address, so
        # the SNI is the only NAME on the wire and has to win. Here the client NAMED its
        # destination in a handshake gori already gated on (`socks5_allowed?`), so letting a
        # ClientHello relabel it hands History, the scope lens and the passthrough list a name
        # the client invented while gori dials somewhere else — the exact derivation this
        # listener exists to make unnecessary. A client that declared an IP LITERAL has named
        # nothing, so the SNI still answers there.
        serve_pinned_tls(client, stream, dst, declared_name: target.named? ? target.host : nil)
      elsif h2c_preface?(first)
        # `origin_dst: nil` — the reverse listener's answer, not the transparent one's. That
        # argument exists to PIN a dial to an address the kernel named when the request's own
        # name might be something else; here the name IS the request, so a pin would only be a
        # second copy of it wearing a label ("the kernel said so") that is not true.
        serve_h2c(client, stream, target.host, target.port, origin_dst: nil)
      else
        # `fixed_host`/`fixed_port`, the REVERSE listener's shape rather than the transparent
        # one's `origin_dst`. The client DECLARED this authority, so it is what History, scope
        # and the sandbox must be told — `origin_dst` would pin only the DIAL and leave a `Host`
        # header the client also chose deciding everything else. `rewrite_fixed_host` stays
        # false: the operator did not ask for the request to be rewritten, and those are the
        # client's own bytes (P7).
        #
        # `self_addr` + `local_host` arm `loops_to_self?` inside `ClientConn` too. Not because a
        # later request can name a different host — with `fixed_host` set, `resolve_forward`
        # holds every ordinary request to the declared destination, absolute-form INCLUDED —
        # and `resolve_forward` now normalises that form to origin-form rather than putting a
        # proxy-only request line on an origin's wire — and the one shape that skipped it
        # (`CONNECT`) is refused outright on a pinned connection. They are passed because that
        # pair is what a pinned `ClientConn` is given everywhere (the reverse listener does the
        # same), and a guard that is armed for a case that cannot arise costs nothing and
        # survives the day the pin changes.
        ClientConn.new(stream, "http", @sink, fixed_host: target.host, fixed_port: target.port,
          listener_pinned: true,
          rewriter: @rewriter, interceptor: @interceptor, host_overrides: @host_overrides,
          self_addr: {@host, @port}, local_host: local_host, extractor: @extractor,
          h2_offer: H2Offer::Cleartext, client_tls: false).run
      end
    end

    # A refused handshake, on the record. `gori.log` is where an operator does not look, and a
    # SOCKS listener that closes connections in silence is indistinguishable from a broken one —
    # which is the whole lesson of #729/#755 one protocol over.
    private def socks5_refused(client : TCPSocket, reason : String?,
                               target : Socks5::Target? = nil, record : Bool = true) : Nil
      if reason && record
        # Bounded the way `log_compressed_skip` is, and for the same reason: the sentences are
        # few, the connections offering them are not.
        if @socks5_logged.size < SOCKS5_LOG_CAP && @socks5_logged.add?(reason)
          ::Log.warn { "socks5 #{BindAddress.authority(@host, @port)}: refused — #{reason}" }
        end
        ClientConn.record_listener_refusal(@sink, target.try(&.host) || "", target.try(&.port) || 0,
          "SOCKS5 refused: #{reason}")
      end
      close_client(client)
    end

    private def serve_transparent(client : TCPSocket) : Nil
      first, stream = route_prefix(client, peek_transparent_first(client))
      tls = !!(first && !first.empty? && first[0] == Tls::ClientHello::RECORD_HANDSHAKE)
      # Read the original destination ONCE, before the branch, and hand the same answer to both
      # halves. That is the property `Settings::Listener#effective_target_port(tls)` existed to
      # hold — the cleartext and TLS branches cannot disagree about the destination — now
      # covering the address as well as the port.
      dst = transparent_dst(client, tls)
      if tls
        serve_pinned_tls(client, stream, dst)
      elsif h2c_preface?(first)
        serve_transparent_h2c(client, stream, dst)
      else
        # `Cleartext`: the first byte was not a ClientHello, so this transparent connection
        # arrived with no TLS handshake and therefore no ALPN offer.
        ClientConn.new(stream, "http", @sink, rewriter: @rewriter, interceptor: @interceptor,
          host_overrides: @host_overrides,
          default_port: Settings.listener_target_port(@target_port, tls: false),
          origin_dst: dst, extractor: @extractor, h2_offer: H2Offer::Cleartext, client_tls: false).run
      end
    end

    # How many leading bytes the discriminator needs before it may COMMIT this connection to a
    # protocol. `Tls::ClientHello.record_start?` states its own half of the contract — "fewer
    # than two bytes is not a yes; the caller must read the second before it can route on it" —
    # and `H2::Frame::PREFACE_FLOOR` states the other. Every other opening byte decides on one
    # octet and has nothing extra to wait for, which is the CONNECT path's rule too.
    private def route_want(first : UInt8) : Int32
      return 2 if first == Tls::ClientHello::RECORD_HANDSHAKE
      return H2::Frame::PREFACE_FLOOR if first == 0x50_u8 # 'P': "PRI ", but also POST/PUT/PATCH
      1
    end

    # The routing discriminator, and the stream every downstream handler must be given.
    #
    # `IO::Buffered#peek` is ONE `read(2)`'s worth of bytes — it refills only when the buffer is
    # empty — so it can legitimately hand back a single octet, and the listeners fed that answer
    # straight into two-byte and four-byte tests. A ClientHello split `[0:1] / [1:]` across two
    # writes therefore failed `record_start?` and fell down the HTTP/1.1 path (no MITM, no
    # capture, a flow whose method is `"\x16"`), and a preface split after `"P"` was refused as
    # "an h2/gRPC client preface on the HTTP/1.1 path". Nothing exotic produces the split: a
    # `TCP_NODELAY` client, a PMTU boundary, or an SSL layer that writes its record header
    # separately is enough. The CONNECT path never had this — it fills with `read_peek(first, N)`.
    #
    # Filling means CONSUMING, so the bytes are handed back through a `PrefixIO` and the caller
    # passes THAT on (P7: the chosen handler still sees the complete stream). The common path
    # never gets there: `peek` already answered with enough, and the socket itself is returned,
    # so nothing is consumed and nothing is allocated — which is what keeps `peek_sni` and
    # `Frame.read_preface` reading their own bytes off the socket exactly as before.
    #
    # A read that FAILS or times out mid-fill returns the short prefix rather than raising. Both
    # tests then answer false and the connection goes down the h1 path, where `ClientConn`
    # records what it finds — the same disposition it would have had before, never a dropped
    # connection over a byte that never came.
    private def route_prefix(client : TCPSocket, peeked : Bytes?) : {Bytes?, IO}
      return {peeked, client} if peeked.nil? || peeked.empty?
      want = route_want(peeked[0])
      return {peeked, client} if peeked.size >= want
      buf = Bytes.new(want)
      # COPY before consuming: `peek` returns a view into the socket's own buffer, which the
      # reads below overwrite.
      peeked.copy_to(buf[0, peeked.size])
      got = peeked.size
      client.skip(got)
      begin
        while got < want
          byte = client.read_byte
          break unless byte
          buf[got] = byte
          got += 1
        end
      rescue IO::Error
        # A short prefix is an answer; see above. (`IO::TimeoutError` is an `IO::Error`.)
      end
      prefix = buf[0, got]
      {prefix, PrefixIO.new(prefix, client)}
    end

    # `client.peek` — the first-byte discriminator the reverse and transparent listeners route
    # on — with the #755 record attached to the one way it can time out: a peer that connected
    # and sent NOTHING. Server-speaks-first (SMTP/IMAP/POP3/MySQL, where the SERVER greets) makes
    # exactly that shape, and these two listeners are the only ones it can reach — a forward
    # proxy needs a CONNECT, which is bytes. Without this the timeout raised here, was swallowed
    # by `serve_connection`'s rescue and the fd closed with nothing recorded anywhere, so the fix
    # in `ClientConn#read_client_head` was unreachable on the paths that need it most.
    #
    # `opened` is the clause the flow's sentence opens with, for the one caller whose client did
    # NOT arrive in silence: a SOCKS5 peer completed a whole handshake — version, method list,
    # a CONNECT that gori gated and granted — before going quiet, and telling the operator it
    # "sent zero bytes" sent them looking for a client that never connected.
    #
    # RE-RAISES after recording, deliberately: every existing control path is unchanged — the
    # accept-path rescue still closes the fd and the `ensure` still frees the slot. Only the
    # silence is gone. A drip-feed that stalls mid-head is NOT this: it never reaches here,
    # because `peek` returns as soon as one byte lands.
    private def peek_first(client : TCPSocket, scheme : String, host : String, port : Int32,
                           opened : String? = nil) : Bytes?
      client.peek
    rescue ex : IO::TimeoutError
      ClientConn.record_silent_client(@sink, scheme, host, port, client_tls: false, opened: opened)
      raise ex
    end

    # `peek_first` for a SOCKS5 destination `network.tls_passthrough` lists: the same peek under
    # `PASSTHROUGH_PEEK_WAIT` instead of the 30 s baseline, answering nil when the deadline
    # expires with the client still silent.
    #
    # nil means EXACTLY that. `IO::Buffered#peek` returns an EMPTY slice at EOF and raises
    # `IO::TimeoutError` on the deadline, so the two ways a connection can produce no bytes stay
    # apart: a client that hung up is `Bytes.empty` and falls through to `route_prefix`, which
    # hands it to `ClientConn` to dispose of exactly as it always has. Only a peer still holding
    # the socket open reaches the relay.
    #
    # Does NOT record `record_silent_client`, and that is the point of having a second spelling.
    # That flow says "gori waited 30 s and gave up"; here gori waited a second and then did
    # something — `note_passthrough_blackout` is the sentence for what it did.
    #
    # The baseline is restored on every exit. Leaving a one-second read timeout on a socket that
    # goes on to become a captured HTTP connection would turn every think-time pause on it into
    # a dead peer.
    private def peek_passthrough_first(client : TCPSocket) : Bytes?
      SocketTuning.arm(client, PASSTHROUGH_PEEK_WAIT)
      begin
        client.peek
      rescue IO::TimeoutError
        nil
      ensure
        SocketTuning.arm(client, SocketTuning::CLIENT_IO_TIMEOUT)
      end
    end

    # What `network.tls_passthrough` cost this destination, told to the operator where they will
    # see it. A blind relay produces no flow by construction, so without this the History for a
    # listed host is empty whether the client sent nothing, sent everything, or never connected
    # — the "nothing came vs nobody looked" failure (P4) that the whole of R1 is about.
    #
    # ONCE per destination per listener, because the sentence is about the SETTING and not about
    # this connection: `ssh -D` opens a connection per session and a row apiece would drown the
    # History this tool exists to produce, the same measurement that took the connect-and-close
    # row out of `serve_socks5`. The message says so in as many words, so a reader does not take
    # the single row for a single connection.
    #
    # Written BEFORE the dial, which is why it describes the POLICY rather than an outcome:
    # `relay_passthrough` does not return until the tunnel is over, and an advisory an operator
    # reads after the session has ended is one they cannot act on. A dial that then fails falls
    # back to the ordinary wait and records its own flow, so nothing here has to promise what
    # this particular connection did.
    private def note_passthrough_blackout(target : Socks5::Target) : Nil
      where = BindAddress.authority(target.host, target.port)
      return unless @passthrough_noted.size < PASSTHROUGH_NOTE_CAP && @passthrough_noted.add?(where)
      message = "no capture: #{target.host} is listed in `network.tls_passthrough`, and a client " \
                "completed a SOCKS5 handshake for #{where} without sending a byte for " \
                "#{PASSTHROUGH_PEEK_WAIT.total_seconds.to_i} s — a SERVER-SPEAKS-FIRST protocol " \
                "(SMTP, IMAP, POP3, MySQL, SSH) makes exactly that shape. gori relays those " \
                "connections to the origin byte-exact and records nothing on them, so this row " \
                "is the only trace they leave. It is written ONCE for #{where}; every later " \
                "connection to it is relayed the same way and is equally absent from History. " \
                "Remove the host from `network.tls_passthrough` to capture it instead — a " \
                "client that DOES speak first is unaffected either way: cleartext HTTP to this " \
                "host is still captured and TLS to it is still passed through"
      ::Log.info { "socks5 #{BindAddress.authority(@host, @port)}: #{message}" }
      ClientConn.record_listener_refusal(@sink, target.host, target.port, message)
    end

    # `peek_first` for the transparent listener, which learns its target from the KERNEL rather
    # than from a declaration — so the flow can still name the origin the client was dialling
    # when it went silent, which for a redirected :25 or :143 is the whole diagnosis. `tls: false`
    # is the honest guess for the port default: nothing arrived, so nothing suggested TLS.
    private def peek_transparent_first(client : TCPSocket) : Bytes?
      client.peek
    rescue ex : IO::TimeoutError
      dst = OrigDst.lookup(client)
      ClientConn.record_silent_client(@sink, "http",
        dst ? OrigDst.dial_host(dst) : "",
        dst ? dst.port : Settings.listener_target_port(@target_port, tls: false),
        client_tls: false)
      raise ex
    end

    # The kernel's original destination for this connection as {host, port}, or nil when there
    # is none and the `Host`/SNI derivation has to answer instead.
    private def transparent_dst(client : TCPSocket, tls : Bool) : {String, Int32}?
      found = OrigDst.lookup(client)
      if found
        log_dst_source(true, "#{OrigDst.dial_host(found)}:#{found.port}")
        {OrigDst.dial_host(found), found.port}
      else
        log_dst_source(false, "port #{Settings.listener_target_port(@target_port, tls: tls)}")
        nil
      end
    end

    # Transparent h2c (#737). The kernel's answer is the ONLY destination this branch can have,
    # and that is a property of the protocol rather than a gap in the lookup.
    #
    # Every other transparent branch has a second source when `SO_ORIGINAL_DST`/pf has none: the
    # cleartext branch derives the host from `Host` and the port from the listener's
    # `target_port`, and the TLS branch derives it from the SNI. h2c has neither. The name a
    # client is asking for lives in the `:authority` pseudo-header of the first HEADERS frame,
    # which is HPACK state the relay owns — reading it here would mean decoding a header block
    # outside the connection's decoder and then handing a desynchronised table to the relay, and
    # even then the SECOND stream on the same connection may name a different authority, which
    # is precisely why prior knowledge is only well defined against a known origin.
    #
    # So with no kernel answer there is no destination at all, and the connection is dropped
    # rather than dialled somewhere invented — with a line, because a client that mysteriously
    # fails otherwise leaves no trace anywhere. `log_missing_sni`'s reasoning, applied to the
    # branch that has one fewer fallback than the branch that comment was written for.
    private def serve_transparent_h2c(client : TCPSocket, stream : IO, dst : {String, Int32}?) : Nil
      unless dst
        log_missing_h2c_dst
        return close_client(client)
      end
      serve_h2c(client, stream, dst[0], dst[1], origin_dst: dst)
    end

    # #493's discipline, applied to the destination: an operator looking at a flow that went
    # somewhere unexpected must be able to READ which of the two sources decided it, not infer
    # it from the shape of the mistake. The two are not interchangeable — the kernel's answer is
    # the address the client actually dialled, the derived one is a name the client typed into a
    # header it controls.
    #
    # Logged once per source per listener, following `@@missing_sni_logged` and
    # `PASSTHROUGH_NOTICE_MAX`: the answer changes when the deployment changes, not per
    # connection, so a line per connection would be noise an operator learns to ignore. Both
    # states are announced, and a listener that later starts answering the other way says so
    # too — the transition is exactly the moment worth hearing about.
    private def log_dst_source(from_socket : Bool, detail : String) : Nil
      return if from_socket ? @socket_dst_logged : @derived_dst_logged
      if from_socket
        @socket_dst_logged = true
        ::Log.info { "transparent listener #{BindAddress.authority(@host, @port)}: original destination read from the socket via #{OrigDst.mechanism} (#{detail}) — this is logged once" }
      else
        @derived_dst_logged = true
        why = OrigDst.unavailable_reason || "the kernel has no original destination for this connection (nothing redirected it here?)"
        ::Log.info { "transparent listener #{BindAddress.authority(@host, @port)}: destination DERIVED from the client's Host header / TLS SNI — #{why}; #{detail} — this is logged once" }
      end
    end

    # Transparent HTTPS: read the destination out of the ClientHello, then hand the stream to the
    # normal TLS-MITM seam with the bytes replayed. From `intercept` onward this is byte-for-byte
    # the CONNECT path, so ALPN reflection, the passthrough list and capture all behave
    # identically — the only difference is where the hostname came from.
    # Every DROP path here closes the client socket explicitly. Nothing else will: the accept
    # fiber's rescue only covers pre-run setup, and on the normal paths ownership passes to
    # ClientConn or to the TLS socket (whose sync_close tears down the transport). A path that
    # merely returned would leave the client blocked until its own timeout and leak the fd —
    # one per connection, so a client that always fails the gate would exhaust them.
    # A TLS connection whose destination was DECLARED rather than requested in-band — by the
    # kernel on a transparent listener, or by the client's own SOCKS5 CONNECT. Both arrive the
    # same way: bytes that open with a ClientHello and a `{host, port}` from outside the stream.
    # (It was `serve_transparent_tls` until the SOCKS5 listener became its second caller; the
    # body never was transparent-specific.)
    #
    # `declared_name` is the destination the CLIENT NAMED out of band, and only the SOCKS5
    # listener has one — see below for why it outranks the SNI where it exists.
    private def serve_pinned_tls(client : TCPSocket, transport : IO, dst : {String, Int32}?,
                                 declared_name : String? = nil) : Nil
      tls = @tls
      return close_client(client) unless tls
      sni, consumed = Tls::ClientHello.peek_sni(transport)
      stream = PrefixIO.new(consumed, transport)
      # The SNI is the NAME the client asked for, so it stays the destination whenever it is
      # there: it is what the leaf has to be minted for, what the sandbox and the passthrough
      # list are written against, and what History shows. The kernel's address answers the case
      # the SNI cannot — a ClientHello that carries no server_name at all, which until now had
      # no destination and was dropped.
      #
      # The name is no longer what gets DIALLED, though (#529): `dial_addr` below carries the
      # kernel's address down to the two origin dials, so an SNI that names one host while the
      # connection went to another reaches the host it went to. When the SNI IS absent both
      # values are the kernel's address and the pin is a no-op, which is why #528's no-name
      # behaviour is untouched.
      #
      # A DECLARED NAME outranks both, and only the SOCKS5 listener passes one. The reasoning is
      # this method's own, read the other way round: the SNI wins over `dst` because `dst` is an
      # ADDRESS the kernel reported and the SNI is a NAME — but a SOCKS5 client sent its
      # destination as a name, in a handshake gori has already gated (`socks5_allowed?`) and
      # granted. Preferring the ClientHello there let the client relabel a connection it had
      # already declared: `CONNECT 127.0.0.1:19091` with `SNI: evil-sni.example` produced a flow,
      # a scope lens and a `tls_passthrough` match against a name the client invented, while the
      # dial stayed pinned to the declared one. Containment held; the LABEL did not, and this
      # listener exists precisely so no downstream has to recover a name from an SNI.
      #
      # An IP-LITERAL declaration passes `nil` and changes nothing: it names no host, so the SNI
      # is still the only name on the wire — which is what `curl --socks5` (as against
      # `--socks5-hostname`) sends, and what a leaf still has to be minted for.
      host = declared_name || sni || dst.try(&.[0])
      unless host
        # No name and no kernel answer: nothing to mint a certificate for and nothing to gate on.
        # Relaying blind would send an unidentified connection to an unknown origin, so drop it —
        # and say so once, because a client that mysteriously fails otherwise leaves no trace
        # anywhere.
        log_missing_sni
        return close_client(client)
      end
      port = dst.try(&.[1]) || Settings.listener_target_port(@target_port, tls: true)
      # A RESERVED name is never dialled, as on the CONNECT path: ahead of the sandbox for the
      # reason `ClientConn#connect_answered_locally?` gives.
      if Upstream.reserved_self_host?(host, @host_overrides)
        return serve_pinned_self_page(client, host, stream, tls)
      end
      # The sandbox refuses a host that CANNOT be in scope before any handshake, matching the
      # CONNECT path's gate (ClientConn#connect_answered_locally?). There is no way to answer
      # with a 403 here — the client expects TLS, not HTTP — so the connection is dropped.
      return close_client(client) if (ic = @interceptor) && ic.sandbox_blocks_connect?(host, port)
      if Settings.tls_passthrough?(host)
        return close_client(client) if passthrough_refused?(host, port)
        return if relay_passthrough(host, port, stream, client, dst.try(&.[0]))
        # The origin was unreachable, so nothing was relayed. Fall through and MITM instead of
        # dropping: the operator asked not to decrypt this host, not to lose the connection, and
        # the handshake failure they then see names the real problem.
      end
      tls.intercept(host, port, stream, @sink, dial_addr: dst.try(&.[0]))
    end

    # A pinned TLS connection for a reserved host, answered the way the CONNECT path answers it
    # (`ClientConn#serve_self_page_connect`): the setup page under gori's own leaf when the
    # landing page is served, the connection dropped otherwise (the client expects TLS, so there
    # is no 502 to send). Either way nothing is dialled.
    private def serve_pinned_self_page(client : TCPSocket, host : String, stream : IO,
                                       tls : Tls::Tunnel) : Nil
      return unless tls.serve_landing?
      # The address the client reached, not a wildcard bind (`ClientConn#listen_display`).
      local = (client.local_address.address rescue nil)
      tls.intercept_self_page(host, stream, {local || @host, @port})
    ensure
      close_client(client)
    end

    # A passthrough host on a listener that derives or is handed its destination: dial the origin
    # and pipe bytes, never minting a leaf. False when the origin could not be reached AND
    # nothing was consumed, so the caller can still fall through.
    #
    # TWO callers, and the second is what dropped `transparent` from the name. `serve_pinned_tls`
    # reaches it after a ClientHello, which is what "passthrough" reads as. `serve_socks5_target`
    # reaches it BEFORE any client byte at all: the destination arrived in the handshake, so the
    # list can be matched without waiting for the client to speak — which for SMTP/IMAP/SSH is a
    # wait that never ends. Same relay, same "capture nothing" bargain, one home.
    #
    # `pin` applies here for the same reason it applies to the MITM branch, and matters MORE:
    # this connection is relayed undecrypted, so the address gori dials is the only thing that
    # decides where the client's session actually terminates. The passthrough LIST is still
    # matched on the name (`Settings.tls_passthrough?` at each caller) — the operator wrote it
    # against names — which is exactly the split #529 is.
    #
    # `origin_scheme: "https"` — the same answer `dial_tls_result` hardcodes for the decrypting
    # branch, and for both callers. `serve_pinned_tls` has SEEN a ClientHello, so the origin is
    # TLS beyond doubt. `serve_socks5_target` has seen nothing, and the connection may turn out
    # to be SMTP or SSH — but the host is on `tls_passthrough`, a list the operator writes
    # against TLS destinations, and an environment that exports only `HTTPS_PROXY` names the
    # proxy that carries CONNECT tunnels, which is the only shape a passthrough can use anyway.
    # The default `"http"` selected `HTTP_PROXY`/`ALL_PROXY`, so an HTTPS_PROXY-only
    # environment was bypassed for exactly the traffic it exists to carry (#1114).
    private def relay_passthrough(host : String, port : Int32, stream : IO,
                                  client : TCPSocket, pin : String? = nil) : Bool
      if client.gori_proxy_stopped?
        close_client(client)
        return true
      end
      upstream = Upstream.dial(host, port, overrides: @host_overrides, pin: pin, origin_scheme: "https",
        refuse_self: true)
      if client.gori_proxy_stopped?
        upstream.try { |u| u.close rescue nil }
        close_client(client)
        return true
      end
      return false unless upstream
      begin
        client.gori_proxy_upstream = SocketTuning.underlying_socket(upstream)
        return true if client.gori_proxy_stopped?
        SocketTuning.relax(stream)
        SocketTuning.relax(upstream)
        Pump.blind_tunnel(stream, upstream)
      ensure
        client.gori_proxy_upstream = nil
        upstream.close rescue nil
        close_client(client)
      end
      true
    end

    # A blind relay carries requests no gate can read, so the Sandbox lets one through only to a
    # host a HOST rule admits outright (`Scope#blind_relay_allowed?`), not to one only a url-level
    # rule — pinned to it or not — admits some paths of.
    private def passthrough_refused?(host : String, port : Int32) : Bool
      ic = @interceptor
      !ic.nil? && !ic.blind_relay_allowed?(host, port)
    end

    private def close_client(client : TCPSocket) : Nil
      client.close rescue nil
    end

    @@missing_sni_logged = false

    private def log_missing_sni : Nil
      return if @@missing_sni_logged
      @@missing_sni_logged = true
      ::Log.info { "transparent listener: dropped a TLS connection with no SNI and no original destination from the socket (nothing to derive a destination from) — this is logged once" }
    end

    # Per LISTENER rather than per process, unlike `@@missing_sni_logged` above: the answer this
    # announces is `OrigDst`'s, and two transparent listeners on one host can legitimately get
    # different ones — the same reason `@socket_dst_logged`/`@derived_dst_logged` are instance
    # state. Folding them would silence the second listener's line.
    private def log_missing_h2c_dst : Nil
      return if @missing_h2c_dst_logged
      @missing_h2c_dst_logged = true
      why = OrigDst.unavailable_reason ||
            "the kernel has no original destination for this connection (nothing redirected it here?)"
      ::Log.info do
        "transparent listener #{BindAddress.authority(@host, @port)}: dropped an HTTP/2 " \
        "prior-knowledge connection — #{why}, and h2c carries no Host header or SNI to derive " \
        "a destination from (the `:authority` lives inside the connection's HPACK state). " \
        "Redirect this listener with iptables/pf so the original destination is readable, or " \
        "use a reverse listener with the origin declared — this is logged once"
      end
    end
  end
end
