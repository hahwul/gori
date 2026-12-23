require "./h3/relay"
require "./quic/listener"
require "./tls/tunnel"
require "./upstream_quic"

{% unless flag?(:without_http3) %}
  module Gori::Proxy
    # The QUIC half of an intercepting listener: a UDP socket beside a TCP one, on which gori
    # answers HTTP/3 as the origin the client asked for and relays each request to the real
    # one (#825).
    #
    # ## How a client gets here
    #
    # A forward proxy cannot carry this. `CONNECT` and SOCKS5 tunnel TCP, and a browser told
    # to use a proxy does not speak QUIC at all. So the QUIC listener exists only where the
    # client believes it is talking to the origin itself:
    #
    # * a **transparent** listener — UDP redirected to it (a pf / iptables rule, a DNS answer
    #   or a hosts entry naming gori) — where the destination is the name in the QUIC
    #   ClientHello, on the listener's `target_port` (443 unset);
    # * a **reverse** listener, where it is the configured origin.
    #
    # There is no original-destination lookup for UDP as there is for a redirected TCP
    # connection, so on a transparent listener the SNI is the whole answer and a handshake
    # without one is refused.
    #
    # ## Refusing is the fallback
    #
    # A client that cannot finish a QUIC handshake retries over TCP, which lands on the TCP
    # listener this one sits beside. So every case gori cannot intercept over QUIC is
    # answered by NOT completing the handshake — the request then arrives where gori can
    # handle it, instead of failing in front of the user:
    #
    # * a host under `network.tls_passthrough` or the project's bypass list (there is no
    #   blind relay for UDP; the TCP path has one);
    # * a host the Sandbox refuses outright, or one no rule names (`Scope#connect_verdict`): QUIC dials
    #   the origin before any request, TCP judges the request first;
    # * gori's own reserved host (the CA page is served over TCP);
    # * an origin that just failed to answer QUIC (`@no_h3`).
    #
    # ## What it does not do
    #
    # Retry, stateless reset and 0-RTT, for the reasons `Quic::Listener` gives. A connection
    # that changes address mid-flight (NAT rebinding, migration) is followed: ngtcp2
    # validates the new path and the listener routes by connection id, not by address.
    class H3Server
      # How long an origin that did not answer QUIC is remembered as such. Short: a CDN
      # edge that dropped one handshake answers the next, and the cost of being wrong the
      # other way is one refused handshake and a TCP fallback.
      NO_H3_TTL = 60.seconds
      NO_H3_MAX = 4096
      # The upstream handshake's share of the wait: a client is holding its first request
      # while gori dials.
      DIAL_TIMEOUT = 5.seconds

      getter host : String
      getter port : Int32

      @listener : Quic::Listener?
      @no_h3 = {} of {String, Int32} => Time::Instant
      @logged = Set(String).new

      # `tls` is the TCP listener's tunnel: its CA mints the leaves and its
      # `verify_upstream?` is read per connection, so both transports answer for one host
      # with one certificate and one trust decision. `origin` is a reverse listener's
      # `{scheme, host, port}`.
      def initialize(@host : String, @port : Int32, @sink : FlowSink, @tls : Tls::Tunnel, *,
                     @rewriter : HeadRewriter? = nil, @interceptor : Gori::Interceptor? = nil,
                     @host_overrides : Gori::HostOverrides? = nil, @extractor : ResponseExtract? = nil,
                     @target_port : Int32 = 0, @origin : {String, String, Int32}? = nil,
                     @limits : Quic::Limits = Quic::Limits.new(max_bidi: 100_u64),
                     @origin_limits : Quic::Limits = Quic::Limits.new)
      end

      def listening? : Bool
        !@listener.nil?
      end

      # Connections this listener holds right now.
      def size : Int32
        @listener.try(&.size) || 0
      end

      # Bind the UDP socket and start reading it. Raises what the bind raises.
      def start : Nil
        return if @listener
        address = Socket::Addrinfo.udp(@host, @port).first.ip_address
        socket = Upstream.bind_udp(address)
        @port = socket.local_address.port
        listener = Quic::Listener.new(socket, Quic::Tls.server_context, limits: @limits,
          select_certificate: ->select_certificate(String?, LibSSL::SSL)) { |quic| serve(quic) }
        @listener = listener
        Upstream.register_quic_listener(listener.local_address)
        spawn(name: "gori-h3-listen") { listener.run }
      end

      # Stop listening and end every connection. Unlike the TCP listener there is no
      # "stop accepting, let the accepted finish": every connection lives on the one socket.
      def stop : Nil
        listener = @listener || return
        @listener = nil
        Upstream.unregister_quic_listener(listener.local_address)
        listener.close
      end

      # ---- the handshake -------------------------------------------------------------------------

      # The origin a connection is for, from the name its ClientHello carries.
      private def destination(sni : String?) : {String, Int32}?
        if origin = @origin
          # The CONFIGURED origin, never the SNI, as the TCP reverse listener does: the
          # listener forwards to one place whatever name the client used to reach it.
          return {origin[1], origin[2]}
        end
        name = sni.try(&.strip) || return nil
        return nil if name.empty?
        {name, Settings.listener_target_port(@target_port, tls: true)}
      end

      # Runs INSIDE the TLS handshake, on the fiber feeding a datagram to ngtcp2: it must
      # not wait on anything. Every gate here is a table lookup; the one piece of real work,
      # minting a leaf, is CPU and is cached.
      private def select_certificate(sni : String?, ssl : LibSSL::SSL) : Bool
        unless dest = destination(sni)
          log_once("no-sni") { "refused a QUIC handshake with no server name: there is no destination to relay it to" }
          return false
        end
        host, port = dest
        if reason = refusal(host, port)
          log_once("#{host}:#{reason}") { "QUIC to #{host} refused (#{reason}) — the client falls back to TCP" }
          return false
        end
        cert, key = @tls.ca.leaf_for(host)
        Quic::Tls.install_leaf(ssl, cert, key, @tls.ca.cert)
      rescue ex
        ::Log.warn(exception: ex) { "h3 #{@host}:#{@port}: could not present a certificate for #{sni}" }
        false
      end

      # Why this listener will not intercept QUIC for `host`, or nil. See "Refusing is the
      # fallback" above: each of these has an answer on the TCP path.
      private def refusal(host : String, port : Int32) : String?
        return "gori's own page is served over TCP" if Upstream.reserved_self_host?(host, @host_overrides)
        if ic = @interceptor
          return "out of scope under the sandbox" if ic.sandbox_blocks_connect?(host, port)
          if ic.sandbox_host_undecided?(host, port)
            return "no scope rule names this host, so each request is judged over TCP first; a host rule for it, " \
                   "or a rule that starts with https://#{host}/, keeps HTTP/3"
          end
          return "a bypass host, relayed blind over TCP" if ic.bypass_host?(host, port)
        end
        return "listed in network.tls_passthrough, relayed blind over TCP" if Settings.tls_passthrough?(host)
        if (at = @no_h3[{host, port}]?) && Time.instant - at < NO_H3_TTL
          return "its origin did not answer HTTP/3 a moment ago"
        end
        nil
      end

      private def log_once(key : String, & : -> String) : Nil
        return if @logged.size >= NO_H3_MAX || !@logged.add?(key)
        ::Log.info { "h3 #{@host}:#{@port}: #{yield}" }
      end

      # ---- one connection ------------------------------------------------------------------------

      private def serve(quic : Quic::Conn) : Nil
        quic.await_handshake(quic.limits.handshake_timeout)
        dest = destination(quic.server_name) || return quic.close
        host, port = dest
        upstream, error = Upstream.dial_quic_result(host, port, @tls.verify_upstream?,
          nil, Math.min(Settings.connect_timeout, DIAL_TIMEOUT), overrides: @host_overrides,
          limits: @origin_limits, refuse_self: true)
        unless upstream
          return refuse_origin(quic, host, port, error.try { |e| e.detail || e.cause } || "the QUIC dial failed")
        end
        relay(quic, upstream, host, port)
      rescue Quic::Error
        # The handshake did not finish: a refused certificate, a client that went away.
        quic.close
      end

      private def relay(quic : Quic::Conn, upstream : Quic::Conn, host : String, port : Int32) : Nil
        origin = H3::Conn.new(upstream, server: false, config: H3::Relay::CONFIG)
        client = H3::Conn.new(quic, server: true, config: H3::Relay::CONFIG)
        # Built before either connection starts: the relay taps both control streams for
        # the frame log, and the SETTINGS that opens each is read by `start`.
        relay = H3::Relay.new(client, origin, host, port, @sink, rewriter: @rewriter,
          interceptor: @interceptor, extractor: @extractor)
        origin.start
        # The two QUIC legs have independent SETTINGS. Offer extended CONNECT to the client
        # only when the origin offered it to us, before our control stream is opened.
        if settings = origin.await_settings(1.second)
          if H3::Settings.value(settings, H3::Settings::ENABLE_CONNECT_PROTOCOL) == 1_u64
            client.offer_extended_connect
          end
        end
        client.start
        @no_h3.delete({host, port})
        relay.run
      ensure
        upstream.close
        quic.close
      end

      # The origin has no HTTP/3 gori can reach. The client's requests are not answered —
      # an answer would be an error page for a site that works over TCP — the connection is
      # closed, and the next handshake for this origin is refused outright, so the client
      # settles on TCP after one failed attempt.
      private def refuse_origin(quic : Quic::Conn, host : String, port : Int32, why : String) : Nil
        @no_h3.shift if @no_h3.size >= NO_H3_MAX
        @no_h3[{host, port}] = Time.instant
        log_once("#{host}:dial") { "no HTTP/3 upstream for #{host}:#{port} (#{why}) — closing the client's QUIC connection so it falls back to TCP" }
        quic.close(H3::Code::REQUEST_REJECTED, "no HTTP/3 upstream")
      end
    end
  end
{% end %}
