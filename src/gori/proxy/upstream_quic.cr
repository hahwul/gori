require "./upstream"
require "./quic/client"

# Compiled only into a build that has QUIC: its one caller, `Repeater::H3Engine`, is the
# place that answers for a `-Dwithout_http3` binary.
{% unless flag?(:without_http3) %}
  module Gori::Proxy
    module Upstream
      # Why HTTP/3 cannot ride the upstream proxy a host is routed through. One sentence, shared
      # by every caller, because it is the answer to a question operators will ask the moment a
      # project with a proxy configured meets the HTTP/3 toggle.
      def self.quic_proxy_refusal(host : String, route : Settings::UpstreamRoute) : String
        "HTTP/3 cannot reach #{host} through the upstream proxy configured for it " \
        "(#{proxy_label(route)}): an HTTP CONNECT or SOCKS5 tunnel carries TCP and QUIC is UDP — " \
        "send this request as HTTP/2 or HTTP/1.1, or route the host directly"
      end

      # Open a QUIC connection to `host:port` and finish its handshake with ALPN `h3` — the UDP
      # sibling of `dial_tls_result`, answering the same question the same way: a connection,
      # or a `DialError` saying which layer refused.
      #
      # Everything that decides WHERE a TCP dial goes decides it here too, in the same order:
      # the project's host overrides, the global ones, then `pin` (`connect_target`). So does
      # everything that decides HOW the TLS inside looks: the outbound-TLS policy for the dialed
      # host (client certificate, cipher and group lists), verification, the key log. What a
      # `tls_preset` cannot do is make the ClientHello match a browser's TCP one — a QUIC
      # ClientHello carries `quic_transport_parameters` and offers TLS 1.3 only, whatever the
      # preset says.
      #
      # The one route with no QUIC form is an upstream proxy: see `quic_proxy_refusal`.
      def self.dial_quic_result(host : String, port : Int32, verify : Bool, sni : String? = nil,
                                connect_timeout : Time::Span = Settings.connect_timeout,
                                *, overrides : Gori::HostOverrides? = nil,
                                pin : String? = nil,
                                tls_preset : String? = nil,
                                limits : Quic::Limits = Quic::Limits.new,
                                refuse_self : Bool = false,
                                cancel : Proc(Bool)? = nil) : {Quic::Conn?, DialError?}
        unless resolved = dial_target(host, port, overrides, pin, true)
          return {nil, DialError.new(DialErrorKind::Connect,
            "host override for #{host} is not a dialable address (IP, IP:PORT or [v6]:PORT) — " \
            "fix or remove it; the origin was never contacted")}
        end
        target, target_port = resolved
        unless 0 < target_port <= 65_535
          return {nil, DialError.new(DialErrorKind::Connect,
            "port #{target_port} is out of range (1-65535) — the origin was never contacted")}
        end
        route = Settings.upstream_route(host, "https", port)
        if err = route.configuration_error
          return {nil, DialError.new(DialErrorKind::Proxy, "#{err} — the origin was never contacted")}
        end
        unless route.direct?
          return {nil, DialError.new(DialErrorKind::Proxy, quic_proxy_refusal(host, route))}
        end
        context = client_context(verify, "h3", Settings.outbound_tls_for(host, tls_preset))
        name = sni || host
        quic_connect(bare_host(target), target_port, context, name, connect_timeout, limits, refuse_self, cancel)
      rescue ex
        {nil, DialError.new(DialErrorKind::Tls, cause: exception_cause(ex))}
      end

      # Walk the resolved addresses the way `tcp_connect` does, with one difference that is the
      # whole character of a UDP dial: an address that does not answer costs the full handshake
      # timeout, because silence is all a filtered UDP port ever says. So the timeout is the
      # budget for the WALK, split across the addresses still to try, not a fresh one for each.
      private def self.quic_connect(host : String, port : Int32, context : OpenSSL::SSL::Context::Client,
                                    name : String, timeout : Time::Span,
                                    limits : Quic::Limits, refuse_self : Bool = false,
                                    cancel : Proc(Bool)? = nil) : {Quic::Conn?, DialError?}
        addresses = begin
          ResolverCache.shared.resolve(host, port)
        rescue ex : Socket::Addrinfo::Error
          return {nil, DialError.new(DialErrorKind::Dns, cause: exception_cause(ex))}
        end
        deadline = Time.instant + timeout
        last = nil.as(Quic::Error?)
        addresses.each_with_index do |addrinfo, index|
          left = deadline - Time.instant
          break if left <= Time::Span.zero
          share = left / (addresses.size - index)
          begin
            address = ::Socket::IPAddress.new(addrinfo.ip_address.address, port)
            if refuse_self && quic_listener?(address)
              return {nil, DialError.new(DialErrorKind::Connect,
                "#{host}:#{port} resolves to gori's own QUIC listener (forwarding loop) — add a host " \
                "override naming the origin's real address; nothing was sent")}
            end
            return {Quic::Client.connect(address, context, sni: name, verify_host: name, timeout: share,
              cancel: cancel), nil}
          rescue ex : Quic::Error
            last = ex
            # A certificate the origin presented and gori rejected is the origin's answer on
            # every address; trying the next one would only repeat it.
            break if ex.kind.tls_verify? || ex.kind.tls?
            return {nil, DialError.new(DialErrorKind::Timeout, "the QUIC handshake was cancelled")} if cancel.try(&.call)
          end
        end
        ResolverCache.shared.forget(host, port)
        {nil, quic_dial_error(last, host, port, timeout)}
      end

      # The UDP addresses gori's own QUIC listeners are bound to. `refuse_self` is for the
      # PROXY path, as it is on a TCP dial: a transparent QUIC listener reached through a DNS
      # answer that names gori resolves the same name to itself, and would then accept its
      # own connection as a new client and dial again.
      @@quic_listeners = [] of ::Socket::IPAddress

      def self.register_quic_listener(address : ::Socket::IPAddress) : Nil
        @@quic_listeners << address
      end

      def self.unregister_quic_listener(address : ::Socket::IPAddress) : Nil
        @@quic_listeners.delete(address)
      end

      # The rule `dialed_listener?` applies to a connected TCP socket, asked of an address
      # about to be dialled: a listener's own address, or — under a wildcard bind — any
      # loopback or unspecified one.
      private def self.quic_listener?(target : ::Socket::IPAddress) : Bool
        peer = normalize_host(target.address)
        @@quic_listeners.any? do |bind|
          next false unless bind.port == target.port
          bound = normalize_host(bind.address)
          next true if bound == peer
          next false unless unspecified?(bound)
          next false if bind.family.inet? && peer.includes?(':')
          loopback?(peer) || unspecified?(peer)
        end
      end

      private def self.quic_dial_error(error : Quic::Error?, host : String, port : Int32,
                                       timeout : Time::Span) : DialError
        case error.try(&.kind)
        when Quic::Error::Kind::TlsVerify
          DialError.new(DialErrorKind::TlsVerify, cause: error.try(&.message))
        when Quic::Error::Kind::Tls
          DialError.new(DialErrorKind::Tls, cause: error.try(&.message))
        when Quic::Error::Kind::Timeout
          DialError.new(DialErrorKind::Timeout,
            "no QUIC answer from #{host}:#{port} within #{timeout.total_seconds.round(1)}s — the origin " \
            "may not serve HTTP/3 on UDP #{port}, or UDP is filtered on the way; " \
            "send this request as HTTP/2 or HTTP/1.1")
        when Quic::Error::Kind::Closed, Quic::Error::Kind::Protocol
          DialError.new(DialErrorKind::Connect,
            "#{host}:#{port} refused the QUIC connection: #{error.try(&.message)}")
        else
          DialError.new(DialErrorKind::Connect,
            "no HTTP/3 at #{host}:#{port} — #{error.try(&.message) || "the UDP socket could not be opened"}; " \
            "send this request as HTTP/2 or HTTP/1.1")
        end
      end
    end
  end
{% end %}
