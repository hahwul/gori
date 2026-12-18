require "./conn"
require "../tls/context_factory"

{% unless flag?(:without_http3) %}
  lib LibSSL
    fun gori_ssl_ctx_set_num_tickets = SSL_CTX_set_num_tickets(ctx : SSLContext, num_tickets : LibC::SizeT) : LibC::Int
  end

  module Gori::Proxy::Quic
    # The TLS side of a QUIC endpoint that is not the handshake itself: the contexts, and
    # putting a minted leaf on one accepting handshake.
    module Tls
      # SSL_add1_chain_cert(ssl, x509) — `SSL_ctrl(ssl, SSL_CTRL_CHAIN_CERT, 1, x509)`. The 1
      # is "take your own reference".
      private SSL_CTRL_CHAIN_CERT = 89

      # The context every connection to one QUIC listener starts from. It carries no
      # certificate: the SNI is inside the encrypted Initial, so the leaf is chosen per
      # handshake (`Conn.install_certificate_selector`, then `install_leaf`).
      def self.server_context : OpenSSL::SSL::Context::Server
        ctx = Proxy::Tls::ContextFactory.lean_server
        ctx.alpn_protocol = "h3"
        # No tickets and no early data: a client with nothing to resume cannot send 0-RTT,
        # so no request ever reaches gori in a form an attacker could replay (RFC 9001 §9.2).
        LibSSL.gori_ssl_ctx_set_num_tickets(ctx, 0)
        LibSSL.gori_ssl_ctx_set_max_early_data(ctx, 0)
        Conn.install_certificate_selector(ctx)
        Proxy::Tls::KeyLog.install(ctx)
        ctx
      end

      # Present `cert`/`key` on this handshake, with `ca` after it in the chain (the same
      # [leaf, root] the TCP listener serves, for a client pinning the root's key).
      def self.install_leaf(ssl : LibSSL::SSL, cert : Proxy::Tls::Cert, key : Proxy::Tls::KeyPair,
                            ca : Proxy::Tls::Cert? = nil) : Bool
        return false unless LibSSL.gori_ssl_use_certificate(ssl, cert.handle) == 1
        return false unless LibSSL.gori_ssl_use_privatekey(ssl, key.handle) == 1
        if root = ca
          return false unless LibSSL.ssl_ctrl(ssl, SSL_CTRL_CHAIN_CERT, 1, root.handle.as(Void*)) == 1
        end
        true
      end
    end
  end
{% end %}
