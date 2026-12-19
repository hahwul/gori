require "base64" # Proxy-Authorization credentials (dial_via_proxy)
require "socket"
require "openssl"
require "../settings"
require "../host_overrides"
require "../ip_fold"
require "./socket_tuning"
require "./resolver_cache"
require "./socks5"
require "./tls/client_shape"
require "./tls/key_log"

# OpenSSL's own compiled-in default trust locations — the paths SSL_CTX_set_default_verify_paths
# consults. Not bound by the stdlib, so declared here to let the no-store warning reflect the
# store OpenSSL ACTUALLY uses rather than a guessed path list. Reopening the stdlib's LibCrypto
# inherits its @[Link], so no extra linker directive is needed; both symbols are stable,
# long-standing C API present in OpenSSL and LibreSSL alike.
lib LibCrypto
  fun x509_get_default_cert_file = X509_get_default_cert_file : Char*
  fun x509_get_default_cert_dir = X509_get_default_cert_dir : Char*
end

module Gori::Proxy
  # Dials origin servers and parses authorities. A dialed upstream is reused across a
  # single client connection's keep-alive requests (see ClientConn#acquire_upstream) and
  # closed when that connection ends; there is no cross-connection pool. When an upstream
  # proxy is configured (Settings), every dial is tunnelled through it via CONNECT (so both
  # TLS-wrapping and plaintext forwarding run unchanged over the tunnel).
  #
  # An `http+tls://` route (Settings::UPSTREAM_TLS_KIND) wraps the hop to the PROXY in TLS
  # first, so the CONNECT line — which names the origin — and the Proxy-Authorization header
  # are written inside that session rather than in the clear. That is why every dial entry
  # point returns `IO?` rather than `TCPSocket?`: the socket handed back may be a TCP socket,
  # a TLS socket to the proxy, or (for an https origin through a TLS proxy) origin TLS nested
  # inside proxy TLS. Everything downstream already reads and writes an `IO`.
  module Upstream
    # Run an operation while polling a cooperative stop predicate and closing only the IO it
    # owns when that predicate becomes true. The watcher is joined before returning so a
    # cancelled send cannot leave a fiber behind. TLS dials use this on the underlying socket
    # while OpenSSL performs its handshake; send engines use it on the completed SSL socket.
    #
    # `deadline` is the same close on a wall clock. A per-read io timeout alone lets a peer
    # that drips its bytes, each slice inside the timeout, hold the operation for hours. With
    # no predicate the fiber sleeps straight to the deadline instead of polling. `expired?`
    # says the close was the deadline's, so the caller words a timeout, not a broken stream.
    class CancelWatch
      POLL = 10.milliseconds

      getter? expired = false

      def initialize(@io : IO, @cancel : Proc(Bool)?, @deadline : Time::Instant? = nil)
        @stop = Channel(Nil).new(1)
        @joined = Channel(Nil).new(1)
        spawn do
          while wait = next_wait
            select
            when @stop.receive
              break
            when timeout(wait)
            end
          end
        rescue
          # A broken predicate cannot safely leave an outbound operation running.
          @io.close rescue nil
        ensure
          @joined.send(nil)
        end
      end

      def stop : Nil
        @stop.send(nil)
        @joined.receive
      end

      # How long to sleep before looking again, or nil once `io` has been closed: by the
      # predicate, or by the deadline (which also marks `expired?`).
      private def next_wait : Time::Span?
        if (predicate = @cancel) && predicate.call
          @io.close rescue nil
          return
        end
        due = @deadline
        return POLL unless due
        left = due - Time.instant
        if left <= Time::Span.zero
          @expired = true
          @io.close rescue nil
          return
        end
        @cancel ? {POLL, left}.min : left
      end
    end

    def self.watch_cancel(io : IO, cancel : Proc(Bool)?) : CancelWatch?
      cancel.try { |predicate| CancelWatch.new(io, predicate) }
    end

    def self.with_cancel(io : IO, cancel : Proc(Bool)?, & : -> T) : T forall T
      watcher = watch_cancel(io, cancel)
      begin
        yield
      ensure
        watcher.try(&.stop)
      end
    end

    # A TLS handshake's wall-clock ceiling, in io timeouts. The io timeout bounds each read, so
    # an origin that drips its ServerHello/Certificate records in slices, each inside it, kept
    # a send alive for as long as it liked: the send's own head/body budgets start only once
    # the dial returns. A client handshake waits on the peer at most two or three times, so a
    # handshake that each wait finishes inside today's io timeout still finishes inside this.
    HANDSHAKE_BUDGET_FACTOR = 3

    # Raised by `bounded_handshake` when the ceiling, not the peer, ended the handshake. An
    # `IO::TimeoutError` so every classifier that already reads a timeout as "nothing came back
    # in time" (`tls_dial_error`) keeps doing so; its message carries the ceiling it hit.
    class HandshakeTimeout < IO::TimeoutError
      # The caller's own `deadline` was the nearer ceiling, so it, not this dial, ran out.
      getter? caller_deadline : Bool

      def initialize(budget : Time::Span, @caller_deadline : Bool = false)
        super("the TLS handshake did not complete within #{budget.total_seconds.round(1)}s")
      end
    end

    # Run a TLS handshake (the block) under `cancel` and the HANDSHAKE_BUDGET_FACTOR ceiling.
    # `io` is the transport socket beneath the handshake, never the SSL object being built:
    # closing it is what wakes OpenSSL out of SSL_connect (see `dial_tls_result`). A handshake
    # that finished just as the ceiling closed `io` holds a dead socket, so it is refused too.
    # `deadline` is a caller's own, earlier ceiling (a whole exchange's); the nearer one wins.
    #
    # The watcher fiber runs on every dial, the proxy's own included, where `with_cancel(nil)`
    # started nothing. Measured (--release, loopback TLS 1.3, N=3000, 2026-11-27): the wrapper
    # alone costs ~0.3 µs and 624 B per call; a whole dial went from ~68.0 KB to ~68.8 KB
    # allocated (+1.3%) at ~435 µs either way (run-to-run noise exceeds the delta). That is
    # under 0.1% of the handshake, so the simpler fiber stays.
    def self.bounded_handshake(io : IO, cancel : Proc(Bool)?, io_timeout : Time::Span,
                               deadline : Time::Instant? = nil, & : -> T) : T forall T
      now = Time.instant
      due = now + io_timeout * HANDSHAKE_BUDGET_FACTOR
      capped = false
      if deadline && deadline < due
        due = deadline
        capped = true
      end
      budget = {due - now, Time::Span.zero}.max
      watch = CancelWatch.new(io, cancel, due)
      result = begin
        yield
      rescue ex
        watch.stop
        raise watch.expired? ? HandshakeTimeout.new(budget, capped) : ex
      end
      watch.stop
      return result unless watch.expired?
      result.close rescue nil
      raise HandshakeTimeout.new(budget, capped)
    end

    # Dial the origin (directly, or via the configured upstream proxy's CONNECT
    # tunnel). The returned socket is positioned at the start of the origin stream
    # either way, so callers (dial_tls / the request forwarder) are unaffected.
    def self.dial(host : String, port : Int32,
                  connect_timeout : Time::Span = Settings.connect_timeout,
                  io_timeout : Time::Span = Settings.io_timeout,
                  *, overrides : Gori::HostOverrides? = nil,
                  pin : String? = nil,
                  apply_host_overrides : Bool = true,
                  origin_scheme : String = "http",
                  refuse_self : Bool = false) : IO?
      dial_result(host, port, connect_timeout, io_timeout, overrides: overrides, pin: pin,
        apply_host_overrides: apply_host_overrides, origin_scheme: origin_scheme,
        refuse_self: refuse_self)[0]
    end

    # Like `dial`, but also says WHY there is no socket. Every dial failure used to collapse
    # into one nil, so a corporate proxy answering `407 Proxy Authentication Required` was
    # indistinguishable from a dead origin — and the callers, having nothing else to go on,
    # printed "host unreachable (DNS/refused/timeout)" and sent the operator to debug DNS and
    # firewall rules on a host that was perfectly fine. A bare `TCPSocket?` cannot carry that;
    # this is the shape that can.
    #
    # `refuse_self` is for the PROXY path — every dial a listener makes on a client's behalf.
    # It refuses a connect that reached one of gori's own listeners (`dialed_listener?`), which
    # is the loop no name check can see. Off for gori-originated sends (Repeater, fuzz, …): a
    # send to gori's own listener is just a client of it, and the listener's own dial is the
    # one that would loop.
    def self.dial_result(host : String, port : Int32,
                         connect_timeout : Time::Span = Settings.connect_timeout,
                         io_timeout : Time::Span = Settings.io_timeout,
                         *, overrides : Gori::HostOverrides? = nil,
                         pin : String? = nil,
                         apply_host_overrides : Bool = true,
                         origin_scheme : String = "http",
                         refuse_self : Bool = false) : {IO?, DialError?}
      unless resolved = dial_target(host, port, overrides, pin, apply_host_overrides)
        return {nil, DialError.new(DialErrorKind::Connect,
          "host override for #{host} is not a dialable address (IP, IP:PORT or [v6]:PORT) — " \
          "fix or remove it; the origin was never contacted")}
      end
      target, target_port = resolved
      # Nothing upstream range-checks an h1 Host/absolute-form port, and glibc's getaddrinfo
      # truncates one to 16 bits: `:73616` dials :8080, gori's own listener, past the self-loop
      # guard (which compares the untruncated number). One check here covers every route.
      unless 0 < target_port <= 65_535
        return {nil, DialError.new(DialErrorKind::Connect,
          "port #{target_port} is out of range (1-65535) — the origin was never contacted")}
      end
      # ONE decision point for "how do we reach this host": Settings.upstream_route folds the
      # project pin, the rule table, the legacy scalar, and its environment fallback together.
      # Resolved on the ORIGINAL host, not `target` — a rule is written against the name the
      # operator sees, and a hostname override only changes where we dial (see connect_target).
      route = Settings.upstream_route(host, origin_scheme, port)
      if err = route.configuration_error
        {nil, DialError.new(DialErrorKind::Proxy, "#{err} — the origin was never contacted")}
      elsif route.direct?
        sock, err = direct_dial_result(target, target_port, connect_timeout, io_timeout, refuse_self)
        # A host override moved this dial, so the request's own host:port is not what refused:
        # say where gori actually dialled, or the operator debugs DNS and a port never used.
        if err && err.kind.connect? && !err.detail && {target, target_port} != {pin || host, port}
          err = DialError.new(DialErrorKind::Connect, override_target: Gori::BindAddress.authority(target, target_port))
        end
        {sock, err}
      else
        result = if route.socks5?
                   dial_via_socks5(route, target, target_port, connect_timeout, io_timeout, refuse_self)
                 else
                   dial_via_proxy(route, target, target_port, connect_timeout, io_timeout, refuse_self)
                 end
        note_proxy_leg(route, result[1], host, origin_scheme, port)
        result
      end
    end

    # One unreachable upstream proxy: the `via` line naming the setting that chose it, and when
    # its TCP leg last failed (a reader drops an entry nothing has failed on for a while).
    record Unreachable, via : String, failed_at : Time::Instant

    # Upstream proxies whose last TCP leg failed, by `proxy_label`. Every flow through a dead
    # proxy is an `ERR` row whose reason is only in its detail; a surface that wants to say so
    # once reads this (the TUI does, on its tick). Written on the dial path as one hash store,
    # never waited on (P6). A dial that reached the proxy, whatever it answered, takes its entry
    # back out.
    @@unreachable_proxies = {} of String => Unreachable

    def self.unreachable_proxies : Hash(String, Unreachable)
      @@unreachable_proxies
    end

    private def self.note_proxy_leg(route : Settings::UpstreamRoute, err : DialError?,
                                    host : String, origin_scheme : String, port : Int32) : Nil
      return if err.nil? && @@unreachable_proxies.empty? # the common case allocates nothing
      # A `Dns` error (SOCKS5 with local DNS resolves the destination first) and a credential
      # error both come before the proxy is dialled, so they say nothing about it either way.
      return if err && (err.kind.dns? || route.credential_error)
      label = proxy_label(route)
      # `Connect` on a proxy route is `dial_proxy_leg`'s, the one kind that means the proxy
      # itself did not answer.
      if err.try(&.kind.connect?)
        via = @@unreachable_proxies[label]?.try(&.via) || via(host, origin_scheme, port)
        @@unreachable_proxies[label] = Unreachable.new(via, Time.instant)
      else
        @@unreachable_proxies.delete(label)
      end
    end

    # `connect_target`, or the pin/host as given when overrides are off. Nil only for an
    # override value that does not parse (#1714).
    private def self.dial_target(host : String, port : Int32, overrides : Gori::HostOverrides?,
                                 pin : String?, apply_host_overrides : Bool) : {String, Int32}?
      apply_host_overrides ? connect_target(host, port, overrides, pin) : {pin || host, port}
    end

    # The address to actually dial for `host`: a project override (wins) → a global override
    # (Settings, read live) → `pin` → `host` unchanged, paired with the port to use. ONLY the
    # TCP connect target changes — SNI, the certificate hostname, the Host header, and the
    # upstream-reuse pool key all keep the ORIGINAL host (a /etc/hosts-style resolution
    # override, nothing more).
    #
    # An override MAY now move the port too (`Gori::DialAddress`). It is returned rather than
    # applied at each call site because the port is part of the same answer: the old shape
    # returned a bare host and left every caller to assume the request's port, which is
    # precisely the assumption that made "point this hostname at my local build on :8443"
    # inexpressible. A value with no port keeps the request's own, so every entry written
    # before ports existed means exactly what it always meant.
    #
    # `pin` is the address a TRANSPARENT listener read out of the kernel for this connection
    # (`Proxy::OrigDst`, #528/#529) — where the client was ACTUALLY going, as opposed to the
    # name it wrote in `Host`/SNI. It joins this chain rather than replacing it because the
    # question is the same one: given a name, which address do we connect to? Everything above
    # it in the chain still keeps the name, so a pinned dial is invisible to the certificate,
    # scope, the passthrough list and History — that is the whole point of #529.
    #
    # It sits BELOW both overrides deliberately. An override is a declaration the OPERATOR
    # wrote; the pin closes a hole where the CLIENT decided. Letting the pin win would make a
    # host override a silent no-op on every transparent connection, which is a worse failure
    # than the narrow residual it would remove: a lying `Host` that names an overridden host
    # can still reach that override's address, but only an address the operator already put in
    # their own table by name.
    private def self.connect_target(host : String, port : Int32, overrides : Gori::HostOverrides?,
                                    pin : String? = nil) : {String, Int32}?
      if value = override_address(host, overrides)
        # An unparseable value comes from a hand-edited settings.json / DB row, or from a row
        # an older grammar accepted ("::1:18190", #1714): both writers validate. Nil, so the
        # dial is refused — falling through to the name would silently dial the real host the
        # operator wrote this override to steer away from.
        return nil unless parsed = Gori::DialAddress.parse(value)
        return {parsed.ip, parsed.port || port}
      end
      {pin || host, port}
    end

    # The override VALUE an operator wrote for `host`, from either layer — the per-project
    # table first, then the global `Settings` list — or nil when neither covers it. Still a
    # raw value: `IP` or `IP:PORT`, parsed by `Gori::DialAddress`.
    #
    # Public and shared because "is this host overridden?" is asked in two places and they
    # DRIFTED. `connect_target` below asked both layers; `ClientConn#reserved_self_host?`
    # — the escape hatch that lets a real LAN box called `gori` be proxied instead of being
    # answered by the setup page — open-coded the project layer alone, so an operator who
    # wrote that override in settings.json got a 502 and no way to reach their host. One
    # method means the next reader of the chain cannot disagree with it.
    def self.override_address(host : String, overrides : Gori::HostOverrides?) : String?
      overrides.try(&.connect_address(host)) || Settings.host_override_address(host)
    end

    # Whether `host` is a name gori answers for ITSELF (`SelfPage.magic_host?`) rather than
    # dials, which every listener path has to ask before any dial: the CONNECT path and the
    # cleartext proxy path (`ClientConn#reserved_self_host?`) and the pinned TLS path of the
    # SOCKS5 and transparent listeners (`Server#serve_pinned_tls`). An explicit host override
    # on the name, from either layer, is the escape hatch for a real box called `gori`. One
    # home, because a listener that skipped it dialled the reserved name, and bare `gori`
    # resolves to a stranger on any network with a DNS search domain.
    def self.reserved_self_host?(host : String, overrides : Gori::HostOverrides?) : Bool
      SelfPage.magic_host?(host) && override_address(host, overrides).nil?
    end

    # True when dialing `host:port` (after override resolution) would connect back
    # to gori's own listener `self_addr` — an unbounded self-proxy loop (gori dials
    # itself, its accept loop treats that as a new client, re-resolves the same
    # target, dials itself again…). Triggered when a hostname override — or a request
    # Host — points at the proxy's own bind. Only a matching port on a loopback/wildcard/
    # self address counts (see reaches_self?), so proxying a real external host on the
    # same port is unaffected.
    #
    # `local_host` is the concrete address the client actually reached us on
    # (the accepted socket's local address). Under a wildcard bind (0.0.0.0 / ::)
    # the proxy answers on EVERY interface, so a Host that matches the LAN/interface
    # IP the client connected through is just as much "self" as loopback is —
    # `self_addr[0]` alone ("0.0.0.0") can't see that. Nothing else can be bound on
    # that IP:port, so matching it never refuses legitimate traffic.
    #
    # A NAME is judged as written, never resolved; one that resolves to our own listener is
    # caught after the connect instead (`dialed_listener?`, on every proxy-path dial). This
    # check stays because it refuses before any socket is opened.
    def self.loops_to_self?(host : String, port : Int32, overrides : Gori::HostOverrides?,
                            self_addr : {String, Int32}, local_host : String? = nil) : Bool
      # The port gate is asked AFTER the override is resolved, not before. An override may now
      # move the port, so the question "would this dial land on our own listener?" is about the
      # port we will ACTUALLY dial — testing the request's port first would let an override
      # pointing at gori's own bind walk straight into the self-proxy loop this exists to stop.
      # An unparseable override is refused by the dial itself, so it never reaches ourselves.
      return false unless target = connect_target(host, port, overrides)
      addresses_self?(target[0], target[1], self_addr, local_host)
    end

    # True when the request LITERALLY targets gori's own listener `self_addr` — the
    # "someone pointed a browser straight at the proxy" case that serves the self-page.
    # Same loopback/wildcard/port-scoped test as loops_to_self? but WITHOUT the hostname-
    # override step, so an override that happens to point a real domain at the bind still
    # falls through to the 502 self-loop refusal (the user meant that mapped host, not the
    # welcome page) rather than getting the landing page. `local_host` — see loops_to_self?:
    # the concrete IP the client reached us on, which is what makes the landing page work
    # for a device hitting `http://<LAN-IP>:port/` against a 0.0.0.0 listener.
    def self.addresses_self?(host : String, port : Int32, self_addr : {String, Int32},
                             local_host : String? = nil) : Bool
      return false unless port == self_addr[1]
      target = normalize_host(host)
      bind = normalize_host(self_addr[0])
      return true if target == bind
      return true if local_host && target == normalize_host(local_host)
      reaches_self?(target, bind)
    end

    # The shared "would dialing `target` land back on our own listener?" test, reached
    # only after the port gate and the literal bind/local_host matches above.
    #
    # A LOOPBACK target reaches us when we are bound to loopback or to a wildcard. An
    # UNSPECIFIED target (0.0.0.0 / ::) is loopback-EQUIVALENT and must ride the SAME
    # gate: the OS routes a connect() to the all-zero address onto loopback, so dialing
    # 0.0.0.0:<our port> lands on our own listener exactly as 127.0.0.1:<our port> does.
    # Without this, one `GET http://0.0.0.0:<port>/` against the default 127.0.0.1 bind
    # made gori dial itself, accept that as a fresh client, re-resolve the same target
    # and dial itself again — 2048 connections (the MAX_CONNECTIONS cap) in 3 seconds,
    # after which accept() stalls and the proxy is wedged.
    #
    # The `(loopback?(bind) || wildcard?(bind))` half is NOT redundant for the wildcard
    # target, it is the false-positive guard: a listener on a concrete LAN address is
    # genuinely NOT reachable by dialing 0.0.0.0 (measured — the connect is refused), so
    # matching a wildcard target unconditionally would 502 legitimate traffic for anyone
    # proxying a real host on gori's port, which is a worse failure than the loop.
    private def self.reaches_self?(target : String, bind : String) : Bool
      (loopback?(target) || unspecified?(target)) && (loopback?(bind) || wildcard?(bind))
    end

    private def self.normalize_host(h : String) : String
      h = h[1...-1] if h.starts_with?('[') && h.ends_with?(']') # strip IPv6 brackets
      # Unwrap a v4-mapped literal, the same rule (and reason) as `OrigDst.dial_host`. Under a
      # dual-stack `::` bind the kernel reports an accepted IPv4 connection's local address as
      # `::ffff:192.168.1.5` while the client's `Host` says `192.168.1.5`, so the `local_host`
      # comparisons in `loops_to_self?`/`addresses_self?` — the whole reason that parameter
      # exists ("a Host that matches the LAN/interface IP the client connected through") — could
      # never match, and a LAN device got neither the CA-download page nor the self-loop refusal.
      h = h.lchop("::ffff:") if h.starts_with?("::ffff:") && h.count('.') == 3
      h.downcase
    end

    # `h` with one trailing root dot removed: `localhost.` is the same name as `localhost` to
    # every resolver (verified: it dials a 127.0.0.1 listener), but to a string compare it is not.
    private def self.strip_root_dot(h : String) : String
      h.size > 1 && h.ends_with?('.') ? h.rchop('.') : h
    end

    # `h` read as `inet_aton` reads it, folded to a u32 — or nil when it is not that grammar.
    #
    # `parse_ip` is `inet_pton`, which accepts only the full dotted-quad. The RESOLVER every
    # dial goes through is `inet_aton`-flavoured and accepts far more, all of which reach a
    # 127.0.0.1 listener (measured on this platform): a bare 32-bit decimal (`2130706433`), a
    # hex or octal form (`0x7f000001`, `017700000001`), and the short dotted forms where the last
    # part fills the remaining low bytes (`127.1`, `0.0`, `0`). So `unspecified?` returned false
    # for `0` and `0.0` — both all-zero spellings its own comment claims to cover — and
    # `loopback?`'s string fallback knew only the literal `127.` prefix. A client naming gori's
    # own port as `Host: 0:8080` therefore walked past `loops_to_self?` and gori forwarded to
    # itself, accepted that as a fresh client, re-derived the same target, and dialled again:
    # verbatim the accept-loop wedge `reaches_self?` exists to stop.
    #
    # String-local on purpose — no DNS on this path (see `parse_ip`) — and STRICT, because a
    # false positive here 502s legitimate traffic: every part must be numeric and in range, so a
    # hostname (`example.com`, `12345.com`) yields nil rather than an address.
    private def self.inet_aton_u32?(h : String) : UInt32?
      Gori::IpFold.inet_aton_u32?(h)
    end

    # `h` parsed as an IP literal, or nil when it is a hostname ("localhost",
    # "a.example.com") — those never parse, and we deliberately do NOT resolve them (a
    # DNS lookup on this path would be a blocking side effect on every request). Parsing
    # is what makes the classifiers below spelling-proof: Socket::IPAddress canonicalises
    # ::0, 0:0:0:0:0:0:0:0 and 0000:…:0000 to one address, so they test the ADDRESS rather
    # than a hand-kept list of strings that a new spelling silently escapes. The parse cost
    # is irrelevant: both callers sit behind `port == self_addr[1]`, so this only runs for
    # a request already aimed at gori's own listener port.
    private def self.parse_ip(h : String) : Socket::IPAddress?
      Socket::IPAddress.new(h, 0)
    rescue Socket::Error
      nil
    end

    # Address-level classification, with the original string tests kept as a FALLBACK
    # rather than replaced by it: several spellings that genuinely reach a 127.0.0.1
    # listener are rejected by inet_pton ("127.1" dials fine but is not a parseable
    # literal), so dropping the prefix test would regress the exact case it guards.
    # Parsing additionally buys the v4-mapped forms (::ffff:127.0.0.1) for free.
    private def self.loopback?(h : String) : Bool
      h = strip_root_dot(h)
      if ip = parse_ip(h)
        return ip.loopback?
      end
      return true if h == "localhost"
      if v = inet_aton_u32?(h)
        return (v >> 24) == 127 # the whole 127/8 block, however it was spelled
      end
      h.starts_with?("127.")
    end

    # The all-zero address in ANY spelling (0.0.0.0, ::, ::0, 0:0:0:0:0:0:0:0, 0000:…).
    # Settings.bind_host_error accepts every one of these and they all bind as a full
    # wildcard, but a literal-string test only knew "0.0.0.0"/"::" — so under a `::0`
    # bind the loopback/wildcard conjunct collapsed to false for every loopback target
    # and BOTH the self-page (CA download) and the self-loop refusal disappeared.
    private def self.unspecified?(h : String) : Bool
      h = strip_root_dot(h)
      return true if parse_ip(h).try(&.unspecified?)
      inet_aton_u32?(h) == 0_u32 # `0`, `0.0`, `0.0.0`, `0x0` — all-zero, none of them inet_pton
    end

    # A BIND that answers on every interface: the all-zero address, plus the empty string
    # (an unset bind is caller-defaulted, and reading it as a wildcard is the safe side).
    private def self.wildcard?(h : String) : Bool
      h.empty? || unspecified?(h)
    end

    # An IPv6 literal reaches the dial path BRACKETED — that is how it appears in an
    # absolute-form request target and what `URI#host` hands back — but a bracketed string is
    # not an address, so `TCPSocket.new` treats it as a hostname and the resolve fails. gori
    # therefore could not reach an IPv6-literal origin at all (`curl -x … 'http://[::1]:p/'`
    # failed while the same origin answered 200 direct). This file already strips the brackets
    # at the two OTHER places a host becomes an address — `socks5_write_address` and
    # `normalize_host` — and `dial_via_proxy` adds them back for the CONNECT authority; the
    # direct dial was the one site not wired to the same rule.
    private def self.bare_host(h : String) : String
      h.starts_with?('[') && h.ends_with?(']') ? h[1...-1] : h
    end

    # The socket alone, for the callers that already have their own account of a failure
    # (the upstream-proxy dials below: a proxy that does not resolve and a proxy that refuses
    # the port are one problem — "the proxy is unreachable" — and they say so themselves).
    private def self.direct_dial(host : String, port : Int32,
                                 connect_timeout : Time::Span = Settings.connect_timeout,
                                 io_timeout : Time::Span = Settings.io_timeout) : TCPSocket?
      direct_dial_result(host, port, connect_timeout, io_timeout)[0]
    end

    # One QUIC stream window. A burst the peer is allowed to have in flight should fit the
    # socket; the kernel silently caps this at its own maximum, so a host that refuses a
    # raise keeps the default and loss recovery still applies.
    UDP_SOCKET_BUFFER = 1 << 20

    # The one UDP bind. `spec/egress_seam_spec.cr` keeps every `UDPSocket.new` in this file.
    # A failed bind closes the socket before re-raising, so the caller never sees a leaked fd.
    def self.bind_udp(address : ::Socket::IPAddress) : UDPSocket
      socket = UDPSocket.new(address.family)
      begin
        tune_udp(socket)
        socket.bind(address)
      rescue ex
        socket.close rescue nil
        raise ex
      end
      socket
    end

    # The one connected UDP dial. `connect` is what turns an ICMP port-unreachable into
    # ECONNREFUSED on the next send or receive; an unconnected socket would sit out the
    # handshake timeout instead. On Linux that error is delivered only when `IP_RECVERR` /
    # `IPV6_RECVERR` is set — without it a closed port is silence until the handshake timer.
    # A failed connect closes the socket before re-raising.
    def self.connect_udp(remote : ::Socket::IPAddress) : UDPSocket
      socket = UDPSocket.new(remote.family)
      begin
        tune_udp(socket)
        arm_udp_recv_err(socket)
        socket.connect(remote)
      rescue ex
        socket.close rescue nil
        raise ex
      end
      socket
    end

    # Best-effort: a platform that rejects the size keeps its default rather than failing the dial.
    private def self.tune_udp(socket : UDPSocket) : Nil
      socket.recv_buffer_size = UDP_SOCKET_BUFFER
      socket.send_buffer_size = UDP_SOCKET_BUFFER
    rescue Socket::Error
    end

    # linux/in.h values, absent from Crystal's LibC. A listening socket must NOT set these:
    # one unreachable client would surface as an error on the shared fd and stop the listener.
    private def self.arm_udp_recv_err(socket : UDPSocket) : Nil
      {% if flag?(:linux) %}
        on = 1
        level, opt = socket.family.inet6? ? {LibC::IPPROTO_IPV6, 25} : {LibC::IPPROTO_IP, 11}
        LibC.setsockopt(socket.fd, level, opt, pointerof(on), LibC::SocklenT.new(sizeof(Int32)))
      {% else %}
        # BSD already delivers the ICMP error on a connected UDP socket. Touch the
        # argument so the parameter is live on every target the method compiles for.
        socket.fd
      {% end %}
    end

    # Every accept socket a `Proxy::Server` in this process listens on, for `dialed_listener?`.
    # Closed ones are pruned on the next registration rather than unregistered by `stop`/`rebind`:
    # a closed server can never be the socket a later connect reached.
    @@listeners = [] of TCPServer

    def self.register_listener(server : TCPServer) : Nil
      @@listeners.reject!(&.closed?)
      @@listeners << server
    end

    # True when `sock`, already connected, reached one of gori's own accept sockets. The
    # post-connect half of the self-loop guard: `loops_to_self?` judges the NAME before the dial
    # and deliberately does no DNS, so a hostname that resolves to loopback (`foo.localhost`,
    # or any public A record pointing at 127.0.0.1) walked past it and gori dialled itself,
    # accepted that as a new client, and dialled again until MAX_CONNECTIONS wedged accept().
    # Here the kernel has already answered the resolution question, so this costs no lookup —
    # two getsockname/getpeername calls, and the second only when a listener's port matched.
    #
    # Same rule as `addresses_self?`, asked of the peer the connect actually reached: the bind's
    # own address, or — under a wildcard bind — any address of this host (loopback, or the
    # source the kernel picked for us, which equals the destination only when we dialled
    # ourselves). A v4 wildcard does not answer a v6 peer, so that pair is something else.
    def self.dialed_listener?(sock : TCPSocket) : Bool
      remote = sock.remote_address
      peer = normalize_host(remote.address)
      @@listeners.any? do |srv|
        next false if srv.closed?
        bind = (srv.local_address rescue nil)
        next false unless bind && bind.port == remote.port
        b = normalize_host(bind.address)
        next true if b == peer
        next false unless unspecified?(b)
        next false if bind.family.inet? && peer.includes?(':')
        loopback?(peer) || unspecified?(peer) || peer == normalize_host(sock.local_address.address)
      end
    rescue ::Socket::Error
      false
    end

    # Same dial, paired with WHY there is no socket. A name that does not resolve and a port
    # that refuses are both "no socket", but not the same problem: the first is a name /
    # resolver / scope mistake and nothing was dialed at all, the second is a service that is
    # not there. `Socket::Addrinfo::Error` is raised before the connect is attempted, which is
    # exactly that line, so it earns its own kind instead of being folded into a reachability
    # sentence that lists three causes and commits to none.
    private def self.direct_dial_result(host : String, port : Int32,
                                        connect_timeout : Time::Span = Settings.connect_timeout,
                                        io_timeout : Time::Span = Settings.io_timeout,
                                        refuse_self : Bool = false) : {TCPSocket?, DialError?}
      # Not `TCPSocket.new(host, port)`: on macOS 27 it hands back a REFUSED address as
      # connected (see `tcp_connect`).
      sock = tcp_connect(bare_host(host), port, connect_timeout)
      if refuse_self && dialed_listener?(sock)
        sock.close rescue nil
        return {nil, DialError.new(DialErrorKind::Connect,
          "refusing to proxy to self (loop): #{host}:#{port} connected to gori's own listener")}
      end
      begin
        sock.sync = true # flush writes immediately (P6)
        sock.tcp_nodelay = true
        sock.read_timeout = io_timeout
        sock.write_timeout = io_timeout
        # Keepalive reaps a dead origin on a later relaxed tunnel (WS/SSE/CONNECT/h2 relay),
        # where the io_timeout above is cleared so a legitimately-idle tunnel survives.
        SocketTuning.enable_keepalive(sock)
      rescue
        # A peer RST between connect and option-setup would otherwise leak the open fd
        # (the outer rescue returns nil without closing it) — close it first.
        sock.close rescue nil
        return {nil, DialError::ORIGIN_UNREACHABLE}
      end
      {sock, nil}
    rescue ex : Socket::Addrinfo::Error
      {nil, DialError.new(DialErrorKind::Dns, cause: exception_cause(ex))}
    rescue
      {nil, DialError::ORIGIN_UNREACHABLE}
    end

    # `SO_ERROR`, which LibC does not bind on unix: 4 on Linux, 0x1007 on Darwin and the BSDs.
    private SO_ERROR = {% if flag?(:linux) %} 4 {% else %} 0x1007 {% end %}

    # `TCPSocket.new(host, port, connect_timeout:)`, except that each address's connect is
    # judged by the socket's own pending error.
    #
    # Crystal's event loop finishes a non-blocking connect by calling `connect()` a second time
    # and takes `EISCONN` as success (`Crystal::EventLoop::Polling#connect`, 1.21 and master).
    # macOS 27 answers that second call with EISCONN even when the handshake was REFUSED, and
    # leaves the ECONNREFUSED in SO_ERROR — so a refused address came back as a connected
    # socket that is not one. Two things broke on it: `localhost` (::1 first) never fell through
    # to 127.0.0.1, and a refused origin surfaced as a later option or read failure rather than
    # a connect error. Reading SO_ERROR after the connect is correct on every platform; on one
    # without the quirk it is 0 and costs one syscall per address.
    #
    # The addresses come from `ResolverCache` (a blocking `getaddrinfo` per dial stalled the
    # scheduler). When none of them accepts, the answer is dropped so the next dial asks the
    # resolver again rather than retrying a stale record until its TTL runs out. The error
    # raised when every address fails is the one `Socket::Addrinfo.tcp`'s block form raised.
    private def self.tcp_connect(host : String, port : Int32, timeout : Time::Span?) : TCPSocket
      last = nil.as(Exception?)
      ResolverCache.shared.resolve(host, port).each do |addrinfo|
        # A family the host cannot open (IPv6 disabled, yet `localhost` still resolves ::1
        # first) is one more address that failed, not the end of the walk.
        sock = begin
          TCPSocket.new(addrinfo.family)
        rescue ex : ::Socket::Error
          last = ex
          next
        end
        if err = sock.connect(addrinfo, timeout: timeout) { |e| e }
          sock.close
          last = err
          next
        end
        if errno = pending_error(sock)
          sock.close
          last = ::Socket::ConnectError.from_os_error("connect", errno)
          next
        end
        return sock
      end
      ResolverCache.shared.forget(host, port)
      case last
      when ::Socket::ConnectError
        raise ::Socket::ConnectError.from_os_error("Error connecting to '#{host}:#{port}'", last.os_error)
      when Exception
        raise last
      else
        raise ::Socket::ConnectError.new("connect: no address for #{host}")
      end
    end

    # The error a non-blocking connect left on `sock`, or nil. A getsockopt that itself fails
    # answers nil: it cannot tell us the connect failed, so it must not claim so.
    private def self.pending_error(sock : ::Socket) : Errno?
      {% if flag?(:win32) %}
        # ConnectEx reports a refusal itself, and SO_ERROR there holds a WSA code, not an errno.
        nil
      {% else %}
        err = 0
        len = LibC::SocklenT.new(sizeof(Int32))
        return nil unless LibC.getsockopt(sock.fd, LibC::SOL_SOCKET, SO_ERROR, pointerof(err), pointerof(len)) == 0
        err == 0 ? nil : Errno.new(err)
      {% end %}
    end

    # Connect to the upstream HTTP proxy and CONNECT-tunnel to the origin. Used for
    # BOTH https and plaintext targets (the tunnel is a raw pipe to the origin, so
    # gori's existing TLS-wrap/forwarding works over it). The proxy must permit
    # CONNECT to the target port.
    #
    # Sends Proxy-Authorization when the route carries credentials. Before upstream rules
    # existed this header was never emitted at all, which made gori simply unusable behind an
    # authenticating proxy — there was no setting that could produce it.
    # `route.host`, never the origin and never an override: the proxy is dialed by the address
    # the operator configured for it. `connect_target`/`Settings.host_override_address` sit on
    # the ORIGIN leg (see dial_result), which is the correct half — a hostname override is a
    # resolver override for the destination the operator names in a request, and applying it to
    # the proxy would let one table entry silently redirect the hop that carries the credential.
    private def self.dial_via_proxy(route : Settings::UpstreamRoute,
                                    host : String, port : Int32,
                                    connect_timeout : Time::Span = Settings.connect_timeout,
                                    io_timeout : Time::Span = Settings.io_timeout,
                                    refuse_self : Bool = false) : {IO?, DialError?}
      # A named-but-unset password variable is a CONFIGURATION error and is refused before the
      # socket. The old code read the variable at dial time, got nil, and sent `user:` — an
      # empty password the proxy answers 407 to, which then arrived at the operator as "host
      # unreachable". The name of the variable they forgot to export is the whole answer, and
      # nothing downstream can recover it.
      if err = route.credential_error
        return {nil, DialError.new(DialErrorKind::Proxy, "#{proxy_label(route)}: #{err}")}
      end
      tcp, leg_error = dial_proxy_leg(route, connect_timeout, io_timeout, refuse_self)
      return {nil, leg_error} unless tcp
      # The TLS leg, when there is one, goes FIRST and everything below is written inside it.
      # That ordering is the whole security property of `http+tls://`: the CONNECT request-target
      # names the origin the operator is reaching for, and Proxy-Authorization carries a
      # reusable credential — in the plaintext form both are readable by anything on the path to
      # the proxy. Nothing about the request is written before this returns.
      if route.tls?
        sock, tls_err = proxy_tls_socket(tcp, route, io_timeout)
        return {nil, tls_err} unless sock
      else
        sock = tcp
      end
      # An IPv6 literal host must be bracketed in the CONNECT request-target / Host header
      # ("CONNECT [::1]:443"), else the upstream proxy sees a malformed authority.
      authority = host.includes?(':') && !host.starts_with?('[') ? "[#{host}]:#{port}" : "#{host}:#{port}"
      sock << "CONNECT #{authority} HTTP/1.1\r\nHost: #{authority}\r\n"
      sock << "Proxy-Authorization: Basic #{basic_credentials(route)}\r\n" if authenticating?(route)
      sock << "\r\n"
      sock.flush
      if err = connect_refusal(sock, route, authority)
        close_proxy_leg(sock, tcp)
        return {nil, err}
      end
      {sock, nil}
    rescue
      close_proxy_leg(sock, tcp)
      {nil, DialError.new(DialErrorKind::Proxy, "#{proxy_label(route)}: the CONNECT exchange failed")}
    end

    # The TCP leg to an upstream proxy, shared by the CONNECT and SOCKS5 routes. `refuse_self`
    # as in `dial_result` (an `HTTP_PROXY` pointed at gori is the self-loop with one more hop).
    private def self.dial_proxy_leg(route : Settings::UpstreamRoute, connect_timeout : Time::Span,
                                    io_timeout : Time::Span, refuse_self : Bool) : {TCPSocket?, DialError?}
      tcp = direct_dial(route.host, route.port, connect_timeout, io_timeout)
      return {nil, DialError.new(DialErrorKind::Connect, "#{proxy_label(route)} unreachable (DNS/refused/timeout) — the origin was never contacted")} unless tcp
      return {tcp, nil} unless refuse_self && dialed_listener?(tcp)
      tcp.close rescue nil
      {nil, DialError.new(DialErrorKind::Proxy,
        "#{proxy_label(route)} is gori's own listener — forwarding through it would loop; " \
        "the origin was never contacted")}
    end

    # Tear down whichever half of the proxy leg exists. `sock` is either `tcp` itself or a TLS
    # socket constructed over it with `sync_close: true`, so closing `sock` closes the fd in
    # both shapes; `tcp` is the fallback for a failure between the connect and the wrap, where
    # `sock` was never assigned and nothing else owns the descriptor. Closing both is safe and
    # is what keeps a half-built TLS proxy leg from leaking an fd per dial.
    private def self.close_proxy_leg(sock : IO?, tcp : TCPSocket?) : Nil
      sock.try(&.close) rescue nil
      tcp.try(&.close) rescue nil
    end

    # The TLS session to the PROXY. Verification is checked against the proxy's own hostname
    # (`route.host` — SNI and the verified name are both that, never the origin's), under the
    # proxy leg's own policy.
    #
    # On failure the caller gets no socket, so this closes `tcp` itself: `Socket::Client.new`
    # frees the SSL object but does NOT close the io it was handed when the handshake raises
    # (`sync_close` transfers ownership only once the constructor returns), which is the same
    # fd-leak `dial_tls_result` guards on the origin leg.
    private def self.proxy_tls_socket(tcp : TCPSocket, route : Settings::UpstreamRoute,
                                      io_timeout : Time::Span) : {IO?, DialError?}
      ssl = bounded_handshake(tcp, nil, io_timeout) do
        OpenSSL::SSL::Socket::Client.new(tcp, context: proxy_tls_context,
          sync_close: true, hostname: route.host)
      end
      ssl.sync = true
      {ssl, nil}
    rescue ex
      tcp.close rescue nil
      {nil, proxy_tls_error(ex, route, io_timeout)}
    end

    # Client contexts for the PROXY leg, keyed by its own policy — a SEPARATE cache from
    # `@@tls_contexts`, which is the origin's.
    #
    # They must not share one. The origin cache is keyed by `{verify, alpn, outbound-TLS
    # policy}`, and all three of those belong to the destination: `verify` is
    # `Settings.verify_upstream?` (what `--insecure-upstream` moves), `alpn` is the protocol the
    # CALLER is about to speak to the origin, and the policy carries a per-host client
    # certificate. Reusing it here would present an origin's client certificate to the proxy,
    # offer `h2` on a leg that only ever speaks an HTTP/1.1 CONNECT, and let `-k` — a statement
    # about one broken origin — silently stop authenticating the proxy that carries every
    # session. The proxy leg gets exactly two knobs and no ALPN.
    @@proxy_tls_contexts = {} of {Bool, String} => OpenSSL::SSL::Context::Client

    # Public for the same reason `context_for_policy` is: a report or a spec that wants to know
    # what gori actually offers the proxy must ask the thing the dial asks, not a second copy.
    def self.proxy_tls_context(verify : Bool = !Settings.upstream_proxy_insecure?,
                               ca : String = Settings.upstream_proxy_ca) : OpenSSL::SSL::Context::Client
      @@proxy_tls_contexts[{verify, ca}] ||= begin
        ctx = base_client_context(verify)
        # ADDITIVE (SSL_CTX_load_verify_locations appends), like apply_system_trust: a private
        # proxy CA is trusted IN ADDITION to the system roots, so configuring one does not
        # quietly stop trusting everything else. Deliberately NOT rescued — a CA path that
        # cannot be loaded must fail the dial with a message rather than silently degrade to
        # the system store and report "the proxy certificate was rejected" instead.
        ctx.ca_certificates = ca if verify && !ca.empty?
        Tls::KeyLog.install(ctx)
        ctx
      end
    end

    # Why the handshake to the proxy failed, in the proxy's own terms. `Proxy` and not `Tls` /
    # `TlsVerify`: those two are verdicts about the ORIGIN — every surface words them with
    # "origin certificate not trusted; retry with --insecure-upstream", advice that is actively
    # wrong here because that flag does not touch this leg and the origin was never contacted.
    # The remedy lives on the proxy's own two settings, so the sentence names them.
    private def self.proxy_tls_error(ex : Exception, route : Settings::UpstreamRoute,
                                     io_timeout : Time::Span) : DialError
      label = proxy_label(route)
      if ex.is_a?(IO::TimeoutError)
        timeout = ex.is_a?(HandshakeTimeout) ? ex.message : "the TLS handshake did not complete within #{io_timeout.total_seconds.round(1)}s"
        return DialError.new(DialErrorKind::Proxy, "#{label}: #{timeout} — the origin was never contacted")
      end
      cause = exception_cause(ex)
      if cause.includes?("certificate verify failed")
        return DialError.new(DialErrorKind::Proxy,
          "#{label}: the PROXY's certificate was rejected — this is the proxy leg, so " \
          "--insecure-upstream (which is about the origin) does not apply; trust its CA with " \
          "network.upstream_proxy_ca, or set network.upstream_proxy_insecure to accept it unverified",
          cause: cause)
      end
      DialError.new(DialErrorKind::Proxy,
        "#{label}: the TLS handshake to the proxy failed — a plaintext CONNECT proxy is " \
        "`http://`, not `#{Settings::UPSTREAM_TLS_KIND}://`", cause: cause)
    end

    # How an error names the upstream proxy. One spelling so a 407 and an unreachable proxy
    # point at the same line of settings.json.
    private def self.proxy_label(route : Settings::UpstreamRoute) : String
      transport = route.socks5? || route.tls? ? route.kind.upcase : "HTTP"
      "upstream #{transport} proxy #{route.host}:#{route.port}"
    end

    # `proxy_label`, but nil for a direct route — the question a FAILURE BUILDER asks once it
    # already has a socket (or a clean EOF) and needs to know whether that socket came through
    # a tunnel. `Settings.upstream_route` is the SAME single decision point `dial_result` reads
    # (see its own comment: "ONE decision point for how do we reach this host"), so re-asking it
    # here — rather than threading a value through every dial's return tuple — reaches every
    # caller (repeater h1/h2/WS engines, ConnPool, the live MITM `ClientConn`) without changing
    # any of their signatures. Public: `Repeater::Engine#no_response_error` has no `DialError` to
    # read (a proxy that opens the tunnel and then goes silent is not a dial FAILURE — the dial
    # succeeded; the silence shows up later, on the first read) and needs to ask this question
    # directly.
    def self.proxied_via(host : String, origin_scheme : String? = nil,
                         origin_port : Int32? = nil) : String?
      route = Settings.upstream_route(host, origin_scheme, origin_port)
      route.direct? ? nil : proxy_label(route)
    end

    # The egress a dial to `host` takes and the setting that chose it, credential-free:
    # `direct (NO_PROXY)`, `upstream HTTP proxy corp:3128 (environment HTTPS_PROXY)` (#1625).
    def self.via(host : String, origin_scheme : String? = nil, origin_port : Int32? = nil) : String
      route, what, name = Settings.upstream_route_sourced(host, origin_scheme, origin_port)
      # Not the configuration error itself: it can quote a proxy value with its userinfo.
      # The send's own failure line says why; this only says where.
      path = if route.invalid?
               "refused — invalid upstream configuration"
             else
               route.direct? ? "direct" : proxy_label(route)
             end
      "#{path} (#{what}#{name ? " #{name}" : ""})"
    end

    # The clause to append when a failure happened on a socket that reached this far via an
    # upstream proxy tunnel and produced no origin bytes at all: a proxy that answers `200
    # Connection Established` and then closes is, on the bare socket, indistinguishable from the
    # ORIGIN itself refusing or hanging — nothing on that socket remembers it came through a
    # tunnel. Left unqualified (`label` rather than re-deriving it) so `DialError#proxy_note` and
    # `proxied_via`'s callers share exactly one wording.
    def self.proxy_tunnel_note(label : String?) : String
      return "" unless label
      " (reached via #{label} — the tunnel produced no data; the proxy may be at fault, not the target)"
    end

    # Whether this route has credentials to present. A username alone is legitimate (some
    # proxies key on it), so either half being present counts.
    private def self.authenticating?(route : Settings::UpstreamRoute) : Bool
      !route.username.empty? || !(route.password || "").empty?
    end

    # base64("user:pass") per RFC 7617. A CR/LF in either half would inject a header line into
    # our own CONNECT request (self-inflicted request smuggling, the #403 shape), so they are
    # stripped rather than trusted: these values come from settings.json and the OS
    # environment, neither of which is validated for wire-safety anywhere else.
    private def self.basic_credentials(route : Settings::UpstreamRoute) : String
      user = route.username.delete { |c| c == '\r' || c == '\n' }
      pass = (route.password || "").delete { |c| c == '\r' || c == '\n' }
      Base64.strict_encode("#{user}:#{pass}")
    end

    # --- SOCKS5 (RFC 1928 + RFC 1929 username/password auth) ----------------------------
    # Reaches an origin through a SOCKS5 proxy — `ssh -D`, Tor, a jump host. The returned
    # socket sits at the start of the origin stream, exactly like the CONNECT path, so every
    # caller (dial_tls, the request forwarder) is unaffected.
    # The wire vocabulary is `Proxy::Socks5`'s — gori speaks both ends of this protocol (a
    # `socks5` LISTENER is the server half) and a second spelling of what a byte means is how
    # the two would drift. RFC 1928's 0xFF "no acceptable methods" is deliberately not tested
    # for here: `socks5_handshake`'s `else` already refuses every method it did not offer, and
    # 0xFF is one of those, so a named branch would look like it narrows a refusal it cannot.

    private def self.dial_via_socks5(route : Settings::UpstreamRoute,
                                     host : String, port : Int32,
                                     connect_timeout : Time::Span = Settings.connect_timeout,
                                     io_timeout : Time::Span = Settings.io_timeout,
                                     refuse_self : Bool = false) : {IO?, DialError?}
      # Same reasoning as the CONNECT path: a named-but-unset password variable is refused
      # before the socket, naming the variable.
      if err = route.credential_error
        return {nil, DialError.new(DialErrorKind::Proxy, "#{proxy_label(route)}: #{err}")}
      end
      sock = nil.as(TCPSocket?)
      targets = socks5_targets(route, host, port)
      if targets.empty?
        return {nil, DialError.new(DialErrorKind::Dns, "destination name resolved to no addresses")}
      end
      handshake_error = false
      targets.each do |target|
        begin
          sock, leg_error = dial_proxy_leg(route, connect_timeout, io_timeout, refuse_self)
          return {nil, leg_error} unless sock
          return {sock, nil} if socks5_handshake(sock, route, target, port)
        rescue
          handshake_error = true
        end
        sock.try(&.close) rescue nil
        sock = nil
      end
      # No locally-resolved address got a tunnel: re-resolve next time (see tcp_connect).
      ResolverCache.shared.forget(bare_host(host), port) unless route.remote_dns?
      if handshake_error
        return {nil, DialError.new(DialErrorKind::Proxy, "#{proxy_label(route)}: the SOCKS5 handshake failed")}
      end
      {nil, DialError.new(DialErrorKind::Proxy, "#{proxy_label(route)} refused the tunnel to #{host}:#{port}")}
    rescue ex : Socket::Addrinfo::Error
      sock.try(&.close) rescue nil
      {nil, DialError.new(DialErrorKind::Dns, cause: exception_cause(ex))}
    end

    # SOCKS5 resolves locally and sends an address literal; SOCKS5H preserves the hostname
    # for proxy-side resolution. Each local result gets a fresh tunnel because a failed
    # SOCKS CONNECT reply leaves that socket unusable for another request.
    private def self.socks5_targets(route : Settings::UpstreamRoute,
                                    host : String, port : Int32) : Array(String)
      return [host] if route.remote_dns?
      bare = bare_host(host)
      return [bare] if parse_ip(bare)
      addresses = ResolverCache.shared.resolve(bare, port).map(&.ip_address.address)
      addresses.uniq!
      addresses
    end

    # Method negotiation → optional auth → CONNECT. False on any refusal, so the caller closes.
    private def self.socks5_handshake(sock : TCPSocket, route : Settings::UpstreamRoute,
                                      host : String, port : Int32) : Bool
      methods = authenticating?(route) ? Bytes[Socks5::AUTH_NONE, Socks5::AUTH_USERPWD] : Bytes[Socks5::AUTH_NONE]
      sock.write(Bytes[Socks5::VERSION, methods.size.to_u8])
      sock.write(methods)
      sock.flush
      return false unless (reply = Socks5.read_exactly(sock, 2)) && reply[0] == Socks5::VERSION
      case reply[1]
      when Socks5::AUTH_NONE
        # The proxy waived auth. Nothing to send even if we hold credentials.
      when Socks5::AUTH_USERPWD
        return false unless socks5_authenticate(sock, route)
      else
        return false # 0xFF "no acceptable methods", or a method we never offered
      end
      socks5_connect(sock, host, port)
    end

    # RFC 1929: VER(1) ULEN(1) UNAME PLEN(1) PASSWD. Status 0 is success.
    private def self.socks5_authenticate(sock : TCPSocket, route : Settings::UpstreamRoute) : Bool
      user = route.username.to_slice
      pass = (route.password || "").to_slice
      return false if user.size > Socks5::MAX_FIELD || pass.size > Socks5::MAX_FIELD
      sock.write(Bytes[1_u8, user.size.to_u8])
      sock.write(user)
      sock.write(Bytes[pass.size.to_u8])
      sock.write(pass)
      sock.flush
      reply = Socks5.read_exactly(sock, 2)
      !!(reply && reply[1] == 0)
    end

    # The CONNECT request, then the reply (whose BND.ADDR must be drained by its own address
    # type, or the socket would be left mid-reply and the origin stream would start desynced).
    #
    # An IP literal target is sent as ATYP IPV4/IPV6; a hostname is sent as ATYP DOMAIN.
    # `socks5_targets` ensures only SOCKS5H reaches this method with a hostname.
    private def self.socks5_connect(sock : TCPSocket, host : String, port : Int32) : Bool
      sock.write(Bytes[Socks5::VERSION, Socks5::CMD_CONNECT, 0_u8])
      return false unless socks5_write_address(sock, host)
      sock.write_bytes(port.to_u16, IO::ByteFormat::BigEndian)
      sock.flush

      return false unless (reply = Socks5.read_exactly(sock, 4)) && reply[0] == Socks5::VERSION
      return false unless reply[1] == 0 # REP: 0 = succeeded; 1-8 are the failure codes
      return false unless bound = socks5_bound_length(sock, reply[3])
      !!Socks5.read_exactly(sock, bound + 2) # BND.ADDR + BND.PORT — drained, not used
    end

    # How many bytes BND.ADDR occupies for `atyp`, consuming the length byte for a DOMAIN
    # reply. nil for an address type the RFC does not define — the reply is then unusable and
    # the socket cannot be trusted to be positioned at the start of the origin stream.
    private def self.socks5_bound_length(sock : TCPSocket, atyp : UInt8) : Int32?
      case atyp
      when Socks5::ATYP_IPV4   then 4
      when Socks5::ATYP_IPV6   then 16
      when Socks5::ATYP_DOMAIN then Socks5.read_exactly(sock, 1).try(&.[0].to_i)
      end
    end

    # ATYP + address. False when a hostname is too long to encode (see Socks5::MAX_FIELD).
    # A host arriving bracketed ("[::1]") is an IPv6 literal — the brackets are URL syntax and
    # must not reach the wire, where the address is 16 raw bytes.
    private def self.socks5_write_address(sock : TCPSocket, host : String) : Bool
      bare = bare_host(host)
      if ip = parse_ip(bare)
        v4 = ip.family == Socket::Family::INET
        sock.write(Bytes[v4 ? Socks5::ATYP_IPV4 : Socks5::ATYP_IPV6])
        sock.write(Socks5.address_bytes(ip))
        return true
      end
      name = host.to_slice
      return false if name.empty? || name.size > Socks5::MAX_FIELD
      sock.write(Bytes[Socks5::ATYP_DOMAIN, name.size.to_u8])
      sock.write(name)
      true
    end

    # Bounds on the upstream proxy's CONNECT reply so a hostile/broken proxy can't
    # make us buffer unboundedly: a single status/header line is capped (gets splits
    # an over-long line into chunks rather than growing one string forever), and the
    # whole header section is capped too. Both are vastly larger than any real reply.
    MAX_CONNECT_LINE    = 8 * 1024
    MAX_CONNECT_HEADERS = 64 * 1024

    # Drain each informational response before reading the final CONNECT reply. A 2xx
    # opens the tunnel immediately after its blank line, leaving its first bytes unread.
    private def self.connect_refusal(sock : IO, route : Settings::UpstreamRoute,
                                     authority : String) : DialError?
      label = proxy_label(route)
      interims = 0
      loop do
        status = read_connect_status(sock, label, authority)
        return status if status.is_a?(DialError)
        parts = status.chomp.split(' ', 3)
        code = parts.size >= 2 ? (parts[1].to_i? || 0) : 0
        case code
        when 200..299
          return nil
        when 100, 102..199
          interims += 1
          if interims > Store::Interims::MAX_RUN
            return DialError.new(DialErrorKind::Proxy, "#{label} sent too many informational CONNECT replies")
          end
        else
          return DialError.new(DialErrorKind::Proxy,
            "#{label} refused CONNECT #{authority}: #{status_text(status)}#{connect_hint(code, route)}")
        end
      end
    end

    # Read one complete response head. Keep the line and section caps for each reply.
    private def self.read_connect_status(sock : IO, label : String, authority : String) : String | DialError
      status = sock.gets('\n', MAX_CONNECT_LINE)
      unless status
        return DialError.new(DialErrorKind::Proxy,
          "#{label} closed the connection before a final reply to CONNECT #{authority}")
      end
      # `gets` with a limit hands an over-long line back in pieces, so a piece is a LINE only
      # when the one before it ended in LF: the CRLF closing an exactly-limit-long header came
      # back alone and read as the blank terminator, opening a tunnel on an incomplete reply.
      unless status.ends_with?('\n')
        detail = if status.bytesize >= MAX_CONNECT_LINE
                   "#{label} sent an oversized CONNECT status line (> #{MAX_CONNECT_LINE} bytes)"
                 else
                   "#{label} sent an incomplete CONNECT reply before the terminating blank line: #{status_text(status)}"
                 end
        return DialError.new(DialErrorKind::Proxy, detail)
      end
      read = 0
      at_line_start = true
      while line = sock.gets('\n', MAX_CONNECT_LINE)
        read += line.bytesize
        if read > MAX_CONNECT_HEADERS
          return DialError.new(DialErrorKind::Proxy,
            "#{label} sent an oversized CONNECT reply header section (> #{MAX_CONNECT_HEADERS} bytes)")
        end
        return status if at_line_start && line.chomp.empty?
        at_line_start = line.ends_with?('\n')
      end
      DialError.new(DialErrorKind::Proxy,
        "#{label} sent an incomplete CONNECT reply before the terminating blank line: #{status_text(status)}")
    end

    # The proxy's status line, made safe to put in an error string / log line: it is remote
    # input, so a hostile proxy could otherwise write control characters (or an endless line)
    # into gori's own output.
    private def self.status_text(status : String) : String
      line = status.chomp.scrub.gsub(/[[:cntrl:]]/, ' ').strip
      line.size > 120 ? "#{line[0, 120]}…" : line
    end

    # What to DO about this refusal. The status alone still leaves an operator guessing which
    # of settings.json / the proxy's ACL / the target is at fault.
    private def self.connect_hint(code : Int32, route : Settings::UpstreamRoute) : String
      case code
      when 407
        if authenticating?(route)
          " — the configured upstream proxy credentials were rejected"
        else
          " — the proxy requires authentication; configure it in Project settings or on a matching upstream rule"
        end
      when 403 then " — the proxy's ACL does not permit CONNECT to that host/port"
      when 502, 503, 504
        " — the proxy could not reach the origin"
      else ""
      end
    end

    # Dials and wraps an origin in TLS (post-CONNECT MITM upstream). `host` is
    # used for SNI and (when verifying) hostname validation. `verify: false`
    # lets the proxy reach origins with self-signed/broken certs (pentest use).
    # `alpn` offers an ALPN protocol (e.g. "h2"); nil leaves it unset so the
    # origin answers HTTP/1.1. The caller checks `ssl.alpn_protocol` for what was
    # actually negotiated.
    # Shared client SSL contexts keyed by {verify, alpn, outbound-TLS policy}. SNI + hostname
    # verification are applied per-CONNECTION on the SSL socket (the `hostname:`
    # arg below), so the context — which only carries verify_mode + ALPN — is safe
    # to share. This avoids a fresh SSL_CTX alloc + set_default_verify_paths (system
    # CA load) + GC finalizer on EVERY flow. Single-threaded fibers → the lazy ||=
    # is race-free.
    #
    # The THIRD key element is load-bearing, not cosmetic. Anything that mutates the context
    # — a per-host client certificate, a protocol floor, a cipher list — must appear in the
    # key or the first context built wins for the whole process: a client certificate would be
    # presented to hosts it was never configured for, and a settings change would silently do
    # nothing. `OutboundTlsRule#cache_key` is that identity, and it is "" for the all-defaults
    # policy so the common case still shares ONE context.
    @@tls_contexts = {} of {Bool, String?, String} => OpenSSL::SSL::Context::Client

    # Standard system CA locations (the same list Go's crypto/x509 probes). A single
    # bundle FILE carries every root, so files are tried first; the DIRS are the
    # hashed-symlink fallback for systems that ship no bundle file. Kept in probe order.
    SYSTEM_CA_FILES = %w[
      /etc/ssl/certs/ca-certificates.crt # Debian/Ubuntu/Alpine/Gentoo
      /etc/pki/tls/certs/ca-bundle.crt # Fedora/RHEL 6
      /etc/ssl/ca-bundle.pem # openSUSE
      /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem # CentOS/RHEL 7+
      /etc/pki/tls/cacert.pem # OpenELEC
      /etc/ssl/cert.pem # Alpine/macOS/OpenBSD/FreeBSD
    ]
    SYSTEM_CA_DIRS = %w[
      /etc/ssl/certs
      /etc/pki/tls/certs
      /system/etc/security/cacerts # Android
    ]

    # First existing CA source among the candidates → {file?, dir?} (a file wins over a
    # dir). A dir must be NON-EMPTY to count: `/etc/ssl/certs` exists as an empty directory
    # on many Linux systems that ship no certs, and treating that as "trust available" would
    # both load an empty store (verify still fails) AND suppress the startup warning in exactly
    # the no-store case it exists for. Pure (no ENV, no side effects) so it is unit-testable.
    def self.resolve_ca_source(files = SYSTEM_CA_FILES, dirs = SYSTEM_CA_DIRS) : {String?, String?}
      if f = files.find { |p| ca_file_usable?(p) }
        {f, nil}
      elsif d = dirs.find { |p| ca_dir_usable?(p) }
        {nil, d}
      else
        {nil, nil}
      end
    end

    # A readable, NON-EMPTY regular file. Non-empty because a zero-byte placeholder bundle at
    # a standard path would otherwise count as "trust available", suppressing the no-store
    # warning while verification silently fails against an empty store. rescue-guarded: a
    # permission error (or a TOCTOU with the Dir.exists? guard) on a probed path must not
    # propagate out of the startup warning check — print_banner has no rescue around it, and
    # apply_system_trust already swallows the same failures on the load side.
    private def self.ca_file_usable?(path : String) : Bool
      File.file?(path) && File.size(path) > 0
    rescue
      false
    end

    # A present, non-empty directory. Same rescue rationale as ca_file_usable?.
    private def self.ca_dir_usable?(path : String) : Bool
      Dir.exists?(path) && !Dir.empty?(path)
    rescue
      false
    end

    # SSL_CERT_FILE / SSL_CERT_DIR are already honoured by SSL_CTX_set_default_verify_paths
    # (run inside Context::Client.new), so when either is set we leave the store to that
    # explicit choice and don't augment it with system paths.
    private def self.env_ca_override? : Bool
      !!(ENV["SSL_CERT_FILE"]?.presence || ENV["SSL_CERT_DIR"]?.presence)
    end

    # Load the OS trust store into a verifying client context. Context::Client.new already
    # ran SSL_CTX_set_default_verify_paths, but a statically-linked (musl) binary's
    # compiled-in OPENSSLDIR often resolves to nothing, leaving the store EMPTY so every
    # upstream HTTPS verification fails (#323). Explicitly loading the system CA bundle (like
    # Go's crypto/x509) makes the SECURE default — verify on — work out of the box. This is
    # ADDITIVE (SSL_CTX_load_verify_locations appends): harmless on a build whose default
    # store already works, a rescue on a build where it is empty. rescue-guarded so a
    # malformed/unreadable bundle can't break context creation.
    def self.apply_system_trust(ctx : OpenSSL::SSL::Context::Client,
                                files = SYSTEM_CA_FILES, dirs = SYSTEM_CA_DIRS) : Nil
      file, dir = resolve_ca_source(files, dirs)
      ctx.ca_certificates = file if file
      ctx.ca_certificates_path = dir if dir
    rescue
      # a malformed bundle at a standard path must not take down TLS entirely; the
      # default store (or #332's visible error on the failed dial) still applies
    end

    # Whether upstream verification has a trust store to check against: an explicit
    # SSL_CERT_FILE/DIR, or a resolvable system CA path. Callers gate the startup warning
    # on this together with verify being on.
    def self.system_trust_available? : Bool
      # Crystal's Windows OpenSSL context imports the Windows root store itself.
      {% if flag?(:win32) %}
        return true
      {% end %}
      return true if env_ca_override?
      return true if openssl_default_store_populated?
      file, dir = resolve_ca_source
      !(file.nil? && dir.nil?)
    end

    # Is OpenSSL's OWN default trust store (the OPENSSLDIR paths compiled into the linked
    # libcrypto) actually populated? A statically-linked musl build's compiled-in path resolves
    # to nothing — the #323 case the warning exists for — but a normal dynamic build (e.g. a
    # Homebrew macOS openssl@3) has a populated default that the hardcoded SYSTEM_CA_* list
    # would MISS, producing a spurious warning even though verification works. Consulting the
    # real default paths keeps the warning accurate on both. Fully guarded — a getter returning
    # null / an unreadable path must never propagate out of the startup check.
    private def self.openssl_default_store_populated? : Bool
      file = default_cert_path(LibCrypto.x509_get_default_cert_file)
      dir = default_cert_path(LibCrypto.x509_get_default_cert_dir)
      !!((file && ca_file_usable?(file)) || (dir && ca_dir_usable?(dir)))
    rescue
      false
    end

    private def self.default_cert_path(ptr : LibCrypto::Char*) : String?
      ptr.null? ? nil : String.new(ptr).presence
    end

    # A one-line operator hint when NO trust store can be resolved (a statically-linked
    # binary on a host without a standard CA bundle). nil when a store is available.
    # Callers surface it only while verify is on. Complements the per-flow error #332 records.
    def self.trust_store_warning : String?
      return nil if system_trust_available?
      "no system CA trust store found — upstream HTTPS verification will likely fail; " \
      "set SSL_CERT_FILE=/path/to/ca-bundle.crt or run with --insecure-upstream"
    end

    private def self.client_context(verify : Bool, alpn : String?,
                                    tls : Settings::OutboundTlsRule = Settings::DEFAULT_OUTBOUND_TLS) : OpenSSL::SSL::Context::Client
      @@tls_contexts[{verify, alpn, tls.cache_key}] ||= begin
        ctx = base_client_context(verify)
        apply_outbound_tls(ctx, tls, alpn)
        Tls::KeyLog.install(ctx)
        ctx
      end
    end

    # What `proxy_tls_context` and `client_context` both start from: no kTLS, then system
    # trust or no verification.
    private def self.base_client_context(verify : Bool) : OpenSSL::SSL::Context::Client
      ctx = verify ? OpenSSL::SSL::Context::Client.new : insecure_client_context
      {% if OpenSSL.has_constant?(:KTLS) %}
        ctx.remove_options(OpenSSL::SSL::Options::ENABLE_KTLS) # see ContextFactory.lean_server
      {% end %}
      apply_system_trust(ctx) if verify && !env_ca_override?
      ctx
    end

    # `Context::Client.new` with verification off, minus the one thing it does that a context
    # which verifies nothing never reads: `set_default_verify_paths`, which parses OpenSSL's
    # whole default CA bundle — a third of a one-shot `gori run send -k https://…` process. The
    # options, modes and verify param are the ones `Client.new` sets, so the ClientHello is the
    # same bytes (spec/proxy/upstream_spec.cr compares the two).
    private def self.insecure_client_context : OpenSSL::SSL::Context::Client
      ctx = OpenSSL::SSL::Context::Client.insecure
      ctx.add_options(OpenSSL::SSL::Options.flags(ALL, NO_TLS_V1, NO_TLS_V1_1,
        NO_SESSION_RESUMPTION_ON_RENEGOTIATION, NO_RENEGOTIATION))
      ctx.add_modes(OpenSSL::SSL::Modes.flags(AUTO_RETRY, RELEASE_BUFFERS))
      ctx.default_verify_param = "ssl_server"
      ctx.verify_mode = OpenSSL::SSL::VerifyMode::NONE
      ctx
    end

    # The TLS context for one outbound-TLS policy, built the way a real dial builds it. Public
    # so the fingerprint report (`gori settings tls-fingerprint`) shows what gori ACTUALLY
    # sends rather than a second, parallel construction of it — the moment the report has its
    # own copy of this wiring, the two can disagree and the report becomes the more convincing
    # of the two lies.
    #
    # Takes a POLICY, not a host: the report walks the rule table, where there is a host
    # pattern and no host to look one up with. A caller holding a host resolves it the way
    # every dial does, with `Settings.outbound_tls_for`.
    def self.context_for_policy(tls : Settings::OutboundTlsRule,
                                verify : Bool = Settings.verify_upstream?,
                                alpn : String? = nil) : OpenSSL::SSL::Context::Client
      client_context(verify, alpn, tls)
    end

    # Apply one destination's outbound-TLS policy to a fresh context: the client certificate to
    # present, the protocol floor, the cipher list, and the permissive switch.
    #
    # Failures here are DELIBERATELY not swallowed. A client certificate that cannot be loaded,
    # or a cipher string OpenSSL rejects, must not degrade into a silent plaintext-policy
    # connection that then fails at the origin — the settings validator checks these at save
    # time, so reaching a raise means a hand-edited file or a file removed since, and the
    # dial_tls_result caller turns it into a recorded Tls error the operator can see.
    private def self.apply_outbound_tls(ctx : OpenSSL::SSL::Context::Client,
                                        tls : Settings::OutboundTlsRule,
                                        alpn : String? = nil) : Nil
      # ALPN is applied even for the all-defaults policy — the caller's own protocol still has
      # to reach the context, which is why this sits ABOVE the `default?` short-circuit.
      apply_alpn(ctx, tls, alpn)
      return if tls.default?
      if tls.client_auth?
        ctx.certificate_chain = tls.client_cert
        # SSL_CTX_use_PrivateKey_file has no passphrase callback set, so OpenSSL would prompt on
        # /dev/tty: a blocking C call that freezes the whole proxy. The save-time check does not
        # cover a hand-edited file or a key replaced since.
        if Tls::KeyPair.encrypted_pem?(tls.client_key)
          raise Gori::Error.new("client_key #{tls.client_key} is passphrase-protected; decrypt it first")
        end
        ctx.private_key = tls.client_key
      end
      apply_tls_floor(ctx, tls.min_version)
      apply_tls_ceiling(ctx, tls.max_version)
      # Lower the security level BEFORE the cipher list: on a distribution built at
      # SECLEVEL=2 the legacy suites a caller names here are rejected outright, so setting
      # ciphers first would raise on exactly the legacy origin this exists to reach. The
      # fingerprint knobs below are applied after it for the same reason.
      ctx.security_level = 0 if tls.permissive
      ciphers = tls.effective_ciphers
      ctx.ciphers = ciphers unless ciphers.empty?
      apply_fingerprint(ctx, tls)
      # Some legacy appliances renegotiate; Crystal's constructor forbids it by default.
      ctx.remove_options(OpenSSL::SSL::Options::NO_RENEGOTIATION) if tls.permissive
    end

    # The #822 ClientHello-shaping knobs: what an anti-bot stack fingerprints. Each raises on
    # a value OpenSSL refuses, per this method's contract above — `Settings.outbound_tls_error`
    # checks all four at save time, so reaching a raise means a hand-edited file.
    private def self.apply_fingerprint(ctx : OpenSSL::SSL::Context::Client,
                                       tls : Settings::OutboundTlsRule) : Nil
      Tls::ClientShape.set_groups(ctx, tls.effective_groups)
      Tls::ClientShape.set_sigalgs(ctx, tls.effective_sigalgs)
      Tls::ClientShape.set_ciphersuites(ctx, tls.effective_ciphersuites)
      # SSL_OP_NO_TICKET drops the `session_ticket` extension from the hello entirely; the
      # default (tickets offered) needs no call, so only the OFF direction is expressed.
      ctx.add_options(OpenSSL::SSL::Options::NO_TICKET) unless tls.effective_session_tickets?
      Tls::ClientShape.request_ocsp_stapling(ctx) if tls.effective_ocsp_stapling?
    end

    # The ALPN offer for this context: the caller's protocol, the destination's configured
    # list, or the safe intersection of the two. See `ClientShape.alpn_offer` — the rule that
    # keeps a configured `h2` off a leg the caller is going to speak HTTP/1.1 on lives there,
    # with its reasoning, rather than being spelled out at each dial site.
    private def self.apply_alpn(ctx : OpenSSL::SSL::Context::Client,
                                tls : Settings::OutboundTlsRule, alpn : String?) : Nil
      offer = Tls::ClientShape.alpn_offer(alpn, tls.effective_alpn)
      Tls::ClientShape.set_alpn(ctx, offer) if offer
    end

    # Move the protocol floor. Crystal's Context::Client.new adds NO_TLS_V1 | NO_TLS_V1_1, so
    # anything below 1.2 is opt-in by REMOVING those options — that constructor default is why
    # a TLS 1.0-only appliance was previously unreachable at any setting.
    private def self.apply_tls_floor(ctx : OpenSSL::SSL::Context::Client, min_version : String) : Nil
      case min_version
      when "tls1.0"
        ctx.remove_options(OpenSSL::SSL::Options.flags(NO_TLS_V1, NO_TLS_V1_1))
      when "tls1.1"
        ctx.remove_options(OpenSSL::SSL::Options::NO_TLS_V1_1)
        ctx.add_options(OpenSSL::SSL::Options::NO_TLS_V1)
      when "tls1.2"
        ctx.add_options(OpenSSL::SSL::Options.flags(NO_TLS_V1, NO_TLS_V1_1))
      when "tls1.3"
        ctx.add_options(OpenSSL::SSL::Options.flags(NO_TLS_V1, NO_TLS_V1_1, NO_TLS_V1_2))
      end
    end

    # Move the protocol CEILING, by refusing every version above it. The old code encoded the
    # belief that a floor is enough to choose a version — it is not: against any origin that
    # also speaks 1.3 (which is every modern one) the handshake lands on 1.3 no matter how low
    # the floor is, so `min_version: "tls1.0"` never answered "does this target still accept
    # TLS 1.0?" and `ciphers` never applied, because SSL_CTX_set_cipher_list governs TLS 1.2
    # and below only. A ceiling is what makes both questions askable.
    #
    # Expressed with the SAME NO_TLS_V1* options as the floor rather than
    # SSL_CTX_set_max_proto_version, so the two halves compose by simple OR: OpenSSL derives
    # the offered range from the union of the disabled versions, so a floor of 1.0 plus a
    # ceiling of 1.0 leaves exactly TLS 1.0 on the table. Mixing the option mask with the
    # min/max_proto_version API would give two mechanisms that must agree, and the API form
    # would silently win over the mask.
    private def self.apply_tls_ceiling(ctx : OpenSSL::SSL::Context::Client, max_version : String) : Nil
      case max_version
      when "tls1.0"
        ctx.add_options(OpenSSL::SSL::Options.flags(NO_TLS_V1_1, NO_TLS_V1_2, NO_TLS_V1_3))
      when "tls1.1"
        ctx.add_options(OpenSSL::SSL::Options.flags(NO_TLS_V1_2, NO_TLS_V1_3))
      when "tls1.2"
        ctx.add_options(OpenSSL::SSL::Options::NO_TLS_V1_3)
      when "tls1.3"
        # Nothing to disable: 1.3 is the highest version this OpenSSL offers. Named so the
        # case is a deliberate no-op rather than looking like an omission.
      end
    end

    # Why an upstream dial failed. Every send path records this so a failed flow says WHAT
    # broke instead of a blanket "connect failed", and each member is a member because its FIX
    # is different: Connect is a reachability problem, Dns is a name/resolver/scope one and
    # nothing was dialed, TlsVerify is the #323 shape whose fix is --insecure-upstream (or
    # SSL_CERT_FILE), Tls is "this port is not TLS" / a protocol-or-cipher refusal where a CA
    # file is the WRONG advice, Timeout is a silent drop where neither TLS remedy can help, and
    # Proxy is none of them — the origin was never contacted, and the fix is a credential or a
    # proxy ACL. A "connect failed" message actively hides all six.
    #
    # A member is only ever reported when the dialer has EVIDENCE for it (see tls_dial_error):
    # inferring one from the caller's verify flag is what made a black hole and a plaintext
    # port both read as an untrusted certificate.
    enum DialErrorKind
      Connect   # TCP connect (to the origin, or to the upstream proxy itself) failed
      Proxy     # the upstream proxy answered and REFUSED the tunnel (407/403/502, SOCKS5 REP≠0)
      Tls       # origin reached, the TLS handshake failed for a reason that is NOT verification
      TlsVerify # origin reached, the handshake got to certificate verification and it rejected the chain
      Timeout   # origin ACCEPTED the connection and then said nothing before the io timeout
      Dns       # the name never resolved, so nothing was dialed at all
    end

    # The kind plus the sentence a surface should show. `detail` is nil only for the plain
    # Connect/Tls cases every caller already words for itself; when it is set it names the
    # thing that refused and what it said, which is the whole point of #F3 — a nil socket
    # cannot say "the proxy you configured wants credentials".
    #
    # `cause` is the opposite half: the underlying library's OWN words (OpenSSL's error
    # string, the resolver's). Unlike `detail` it NEVER replaces the caller's sentence — it is
    # appended as evidence, so "the port may not be TLS" can be checked instead of believed.
    struct DialError
      getter kind : DialErrorKind
      getter detail : String?
      getter cause : String?
      # The upstream proxy this dial's socket came through (see `Upstream.proxied_via`), set
      # ONLY for the kinds where the failure happened after a proxy tunnel opened but before any
      # origin byte arrived (`Tls`, `Timeout`) — never `TlsVerify` (a certificate WAS exchanged
      # and judged, so the origin, not the tunnel, is what failed) and never `Connect`/`Proxy`
      # (those already name the proxy precisely via `detail`, e.g. "…refused CONNECT…"). nil for
      # a direct dial, or for any kind where a proxy tag would be redundant or wrong.
      getter via_proxy : String?

      # The address a DIRECT dial actually tried, when a host override moved it off the
      # request's own host:port — nil otherwise. Never on a proxied dial: there `detail` speaks.
      getter override_target : String?

      def initialize(@kind : DialErrorKind, @detail : String? = nil, @cause : String? = nil,
                     @via_proxy : String? = nil, *, @override_target : String? = nil)
      end

      # Where the failed connect went, worded for a sentence about `host`/`port`: the request's
      # own authority, or the override's address and whose override it is.
      def dialed(host : String, port : Int32) : String
        (t = @override_target) ? "#{t} (host override for #{host})" : "#{host}:#{port}"
      end

      # A direct dial that did not connect. Deliberately carries NO detail: the caller already
      # names the origin in its own idiom ("connect failed: host:port — host unreachable…"),
      # and a second copy of the same fact would read as two failures. Detail is reserved for
      # the cases a caller CANNOT word for itself, which is every one involving a proxy.
      ORIGIN_UNREACHABLE = new(DialErrorKind::Connect)

      # The TLS leg, whichever way it broke. Kept broad on purpose: a caller that only needs
      # "was this the TLS handshake?" keeps working now that verification has its own kind.
      def tls? : Bool
        @kind.tls? || @kind.tls_verify?
      end

      # `cause` parenthesised for interpolation at the end of a sentence that has already
      # named the layer; empty when there is nothing to add, so a caller can splice it
      # unconditionally.
      def because : String
        c = @cause
        c && !c.empty? ? " (#{c})" : ""
      end

      # The proxy-tunnel clause (see `via_proxy` above), appended AFTER `because` — the OpenSSL
      # cause ("Unexpected EOF while reading") and the proxy attribution are two separate facts,
      # not alternatives: the first says WHAT happened, the second says WHERE the fault most
      # likely sits. Empty when this dial was not proxied (or the kind doesn't carry the tag).
      def proxy_note : String
        Upstream.proxy_tunnel_note(@via_proxy)
      end
    end

    # `sni` overrides the name presented in the TLS ClientHello (and, under verify,
    # the name the cert is checked against) WITHOUT changing the dialed host:port —
    # the repeater workbench uses it for domain-fronting / vhost-confusion / IP-direct
    # sends. nil → the dialed host is used (the usual case).
    def self.dial_tls(host : String, port : Int32, verify : Bool, alpn : String? = nil, sni : String? = nil,
                      connect_timeout : Time::Span = Settings.connect_timeout,
                      io_timeout : Time::Span = Settings.io_timeout,
                      *, overrides : Gori::HostOverrides? = nil,
                      pin : String? = nil, tls_preset : String? = nil,
                      cancel : Proc(Bool)? = nil,
                      refuse_self : Bool = false) : OpenSSL::SSL::Socket::Client?
      dial_tls_result(host, port, verify, alpn, sni, connect_timeout, io_timeout,
        overrides: overrides, pin: pin, tls_preset: tls_preset, cancel: cancel,
        refuse_self: refuse_self)[0]
    end

    # Like `dial_tls` but also reports WHY the dial failed (see DialError) as the second
    # tuple element — nil on success. The proxy capture path uses this to record an accurate,
    # actionable upstream error; other callers use `dial_tls` and only need the socket.
    def self.dial_tls_result(host : String, port : Int32, verify : Bool, alpn : String? = nil, sni : String? = nil,
                             connect_timeout : Time::Span = Settings.connect_timeout,
                             io_timeout : Time::Span = Settings.io_timeout,
                             *, overrides : Gori::HostOverrides? = nil,
                             pin : String? = nil,
                             tls_preset : String? = nil,
                             cancel : Proc(Bool)? = nil,
                             refuse_self : Bool = false) : {OpenSSL::SSL::Socket::Client?, DialError?}
      tcp, dial_err = dial_result(host, port, connect_timeout, io_timeout, overrides: overrides, pin: pin,
        origin_scheme: "https", refuse_self: refuse_self)
      return {nil, dial_err || DialError::ORIGIN_UNREACHABLE} unless tcp
      # `hostname:` below is unaffected by `pin` on purpose: SNI and the verified name stay the
      # NAME. A pinned dial reaches the address the client actually connected to and then asks
      # that origin for the name the client asked for — which is what makes the leaf, the
      # passthrough list, scope and History go on working (#529).
      #
      # The outbound-TLS policy is looked up on the DIALED host, not `sni`: a client
      # certificate and a protocol floor belong to the machine we are actually talking to,
      # whereas `sni` deliberately lies about the name for domain-fronting / vhost tests.
      #
      # `tls_preset` is the PER-SEND override (#844): a Repeater tab or a fuzz run that named
      # a fingerprint for THIS send. It narrows the same rule rather than arriving on a second
      # policy path (see `Settings.outbound_tls_for`), so it enters `cache_key` by
      # construction — which is the whole safety property, because two sends with different
      # fingerprints sharing one SSL_CTX would answer the A/B with one handshake.
      tls_policy = Settings.outbound_tls_for(host, tls_preset)
      # TCP establishment stays outside the watcher: it has its own connect timeout and dial
      # result. During the handshake, close the transport socket beneath any proxy TLS wrapper
      # rather than calling SSL.close while OpenSSL is in SSL_connect. Once the SSL socket has
      # been constructed, callers install their normal watcher on that socket for subsequent IO.
      # The same close ends a handshake that outlives its wall-clock ceiling.
      handshake_io = SocketTuning.underlying_socket(tcp) || tcp
      ssl = bounded_handshake(handshake_io, cancel, io_timeout) do
        OpenSSL::SSL::Socket::Client.new(tcp, context: client_context(verify, alpn, tls_policy),
          sync_close: true, hostname: sni || host)
      end
      ssl.sync = true
      {ssl, nil}
    rescue ex
      # A handshake failure inside Socket::Client.new (cert mismatch under verify,
      # expired/self-signed cert, plaintext-on-443, peer reset mid-handshake) does
      # NOT close the underlying socket — sync_close only transfers ownership once
      # the SSL object is constructed. Close `tcp` ourselves or the fd leaks (one
      # per failed origin → fd exhaustion). `tcp` is non-nil here: `dial` never raises
      # (it returns nil), so the only raising step runs after the nil-guard above.
      tcp.try(&.close) rescue nil
      {nil, tls_dial_error(ex, io_timeout, host, port)}
    end

    # What actually broke inside the TLS attempt. This used to be a bare `rescue` that threw
    # the exception away and called every outcome `Tls`, which manufactured a verdict the code
    # had not earned: a socket that accepts the TCP connection and then never speaks (a silent
    # firewall drop, a wedged origin, an inline IPS) was reported as "origin certificate not
    # trusted; retry with --insecure-upstream or set SSL_CERT_FILE" when no certificate had
    # been exchanged at all — a wrong diagnosis with two useless remedies. OpenSSL already
    # separates the cases; this only stops discarding the answer.
    #
    # `host` is the name being dialed — used ONLY to ask `proxied_via` whether this socket came
    # through an upstream proxy tunnel, for the two kinds below where that fact would otherwise
    # be lost: a proxy that answers `200 Connection Established` and then closes leaves a socket
    # that looks, to OpenSSL, exactly like a direct connection to a broken/non-TLS origin — the
    # `Tls`/`Timeout` cases are precisely "origin reached (the tunnel opened) and then nothing
    # came back", which is also exactly what an accept-then-close proxy produces. `TlsVerify` is
    # deliberately excluded: a certificate WAS exchanged and rejected, so real bytes crossed the
    # tunnel and the origin — not the proxy — earned that verdict.
    #
    # Public because `Gori::HttpTransport` wraps its own TLS by hand (gori's service traffic
    # skips host overrides and the outbound-TLS policy, so it cannot go through
    # `dial_tls_result`) and must reach the SAME six verdicts — the alternative is a second
    # classifier that drifts, which is how OAST registration came to report every TLS failure
    # as one unexplained sentence (#1020).
    def self.tls_dial_error(ex : Exception, io_timeout : Time::Span, host : String,
                            origin_port : Int32? = nil) : DialError
      # A read timeout is not a TLS verdict — nothing came back to judge. Naming the layer
      # TLS here is precisely what produced the certificate advice for a black hole, so it
      # gets its own kind and carries how long gori actually waited (the stall was otherwise
      # invisible: a failed dial records no duration). A handshake the wall-clock ceiling ended
      # is the same verdict with a different wait, so it names the ceiling instead.
      if ex.is_a?(IO::TimeoutError)
        waited = ex.is_a?(HandshakeTimeout) ? ex.message : nil
        return DialError.new(DialErrorKind::Timeout,
          cause: waited || "no TLS response within #{io_timeout.total_seconds.round(1)}s",
          via_proxy: proxied_via(host, "https", origin_port))
      end
      cause = exception_cause(ex)
      # OpenSSL says "certificate verify failed" for an untrusted chain, an expired leaf AND a
      # hostname mismatch — one kind, and the remedy (a CA file, or -k) is the same for all
      # three. Everything else it raises is a protocol-level refusal, where offering a CA file
      # is the wrong advice.
      return DialError.new(DialErrorKind::TlsVerify, cause: cause) if cause.includes?("certificate verify failed")
      DialError.new(DialErrorKind::Tls, cause: cause, via_proxy: proxied_via(host, "https", origin_port))
    end

    # Longest library verdict worth carrying into a stored flow error. OpenSSL's are ~60 bytes.
    CAUSE_MAX = 200

    # An exception's own words, never empty (a nil/blank message would render as a bare "()")
    # and safe to store: Crystal decorates an IO failure with the object's inspect
    # ("write (#<TCPSocket:0x104245c80>): Broken pipe"), which pins a heap address into a
    # string the operator reads, the DB keeps and HAR/MCP export — and makes two identical
    # failures compare unequal. Control bytes go the same way: a diagnostic is not traffic and
    # must never carry a framing character into whatever renders it.
    private def self.exception_cause(ex : Exception) : String
      raw = ex.message.try(&.scrub) || ""
      raw = raw.gsub(/\s*\(#<[^>]*>\)/, "").gsub(/[\x00-\x1f\x7f]+/, " ").strip
      raw = raw[0, CAUSE_MAX] if raw.size > CAUSE_MAX
      raw.empty? ? ex.class.name : raw
    end

    # A bare (unbracketed) IPv6 literal. The charset guard scrubs and rejects anything
    # outside the v6 alphabet before valid_v6? (mirrors cert_builder's ipv6?), so an
    # invalid-UTF-8 / otherwise odd authority can't raise on this parse path.
    #
    # Public because it is the disambiguation half of `split_host_port`, and the probe
    # rules need exactly that half without the default-port half — their own splitter
    # returns a nilable port. See `Probe::Active::Rule.split_host_port`.
    def self.valid_ipv6?(host : String) : Bool
      return false unless (host.scrub =~ /\A[0-9A-Fa-f:.]+\z/) != nil
      Socket::IPAddress.valid_v6?(host)
    end

    # Splits an "host:port" / "host" authority. Falls back to default_port.
    # Handles bracketed IPv6 ("[::1]" / "[::1]:8080") by returning the bare inner
    # address; an unbracketed authority is a whole IPv6 host ONLY when it is a valid
    # v6 literal ("::1") — a port can't be disambiguated from the address colons
    # without brackets. A multi-colon authority that is NOT a valid v6 literal
    # ("127.0.0.1:19110:bogus") is split on the LAST colon so host:port semantics win
    # and a real port isn't silently swallowed into the host.
    def self.split_host_port(authority : String, default_port : Int32) : {String, Int32}
      if authority.starts_with?('[')
        if close = authority.index(']')
          host = authority[1...close]
          rest = authority[(close + 1)..]
          port = rest.starts_with?(':') ? (rest[1..].to_i? || default_port) : default_port
          return {host, port}
        end
      end
      return {authority, default_port} if valid_ipv6?(authority) # unbracketed IPv6 literal
      idx = authority.rindex(':')
      return {authority, default_port} unless idx
      host = authority[0...idx]
      port = authority[(idx + 1)..].to_i? || default_port
      {host, port}
    end

    # CONNECT's authority is destination input, so a failed explicit port parse must not
    # turn into the default port. Keep `split_host_port` permissive for its other projection
    # callers; this strict sibling is only for opening a client-requested tunnel.
    def self.split_connect_host_port(authority : String, default_port : Int32) : {String, Int32}
      value = authority.strip
      raise Gori::Error.new("CONNECT authority must name a host") if value.empty?

      if value.starts_with?('[')
        closing = value.index(']')
        raise Gori::Error.new("CONNECT authority has an unterminated bracketed host") unless closing
        host = value[1...closing]
        raise Gori::Error.new("CONNECT authority must name a host") if host.empty?
        suffix = value[(closing + 1)..]
        return {host, default_port} if suffix.empty?
        raise Gori::Error.new("CONNECT authority has an invalid port separator") unless suffix.starts_with?(':')
        port = connect_authority_port(suffix[1..])
        return {host, port}
      end

      return {value, default_port} if valid_ipv6?(value)
      colon_count = value.count(':')
      raise Gori::Error.new("CONNECT IPv6 literals must be bracketed") if colon_count > 1
      return {value, default_port} if colon_count == 0

      split = value.index!(':')
      host = value[0...split]
      raise Gori::Error.new("CONNECT authority must name a host") if host.empty?
      port = connect_authority_port(value[(split + 1)..])
      {host, port}
    end

    private def self.connect_authority_port(value : String) : Int32
      if value.empty? || !value.each_char.all?(&.ascii_number?)
        raise Gori::Error.new("CONNECT port must be a decimal number from 0 to 65535")
      end
      port = value.to_i?
      unless port && port <= 65_535
        raise Gori::Error.new("CONNECT port must be a decimal number from 0 to 65535")
      end
      port
    end
  end
end
