require "./lib"

module Gori::Proxy::Quic
  # Why a QUIC connection or one of its streams ended.
  #
  # An `IO::Error`, so a caller that already treats a dead TCP connection as an I/O failure
  # treats a dead QUIC one the same way without learning this type.
  class Error < IO::Error
    enum Kind
      # No answer on UDP, a refused port, a socket that went away.
      Connect
      # The TLS handshake failed for a reason other than the certificate.
      Tls
      # The certificate did not verify.
      TlsVerify
      Timeout
      # A transport-level violation, ours or the peer's.
      Protocol
      # The connection is closed: by the peer (with `code`), or by this side.
      Closed
      # The peer reset or refused one stream; the connection is still up.
      Stream
      # This binary has no QUIC (`-Dwithout_http3`).
      Unavailable
    end

    getter kind : Kind
    # The error code the peer sent, when it sent one.
    getter code : UInt64?
    # Whether `code` is an application (HTTP/3) code rather than a transport one.
    getter? application : Bool

    def initialize(@kind : Kind, message : String, *, @code : UInt64? = nil, @application : Bool = false)
      super(message)
    end
  end

  # RFC 9000 §20.1.
  TRANSPORT_ERRORS = {
    0x00_u64 => "NO_ERROR",
    0x01_u64 => "INTERNAL_ERROR",
    0x02_u64 => "CONNECTION_REFUSED",
    0x03_u64 => "FLOW_CONTROL_ERROR",
    0x04_u64 => "STREAM_LIMIT_ERROR",
    0x05_u64 => "STREAM_STATE_ERROR",
    0x06_u64 => "FINAL_SIZE_ERROR",
    0x07_u64 => "FRAME_ENCODING_ERROR",
    0x08_u64 => "TRANSPORT_PARAMETER_ERROR",
    0x09_u64 => "CONNECTION_ID_LIMIT_ERROR",
    0x0a_u64 => "PROTOCOL_VIOLATION",
    0x0b_u64 => "INVALID_TOKEN",
    0x0c_u64 => "APPLICATION_ERROR",
    0x0d_u64 => "CRYPTO_BUFFER_EXCEEDED",
    0x0e_u64 => "KEY_UPDATE_ERROR",
    0x0f_u64 => "AEAD_LIMIT_REACHED",
    0x10_u64 => "NO_VIABLE_PATH",
  }

  # RFC 9114 §8.1 and RFC 9204 §6.
  H3_ERRORS = {
    0x0100_u64 => "H3_NO_ERROR",
    0x0101_u64 => "H3_GENERAL_PROTOCOL_ERROR",
    0x0102_u64 => "H3_INTERNAL_ERROR",
    0x0103_u64 => "H3_STREAM_CREATION_ERROR",
    0x0104_u64 => "H3_CLOSED_CRITICAL_STREAM",
    0x0105_u64 => "H3_FRAME_UNEXPECTED",
    0x0106_u64 => "H3_FRAME_ERROR",
    0x0107_u64 => "H3_EXCESSIVE_LOAD",
    0x0108_u64 => "H3_ID_ERROR",
    0x0109_u64 => "H3_SETTINGS_ERROR",
    0x010a_u64 => "H3_MISSING_SETTINGS",
    0x010b_u64 => "H3_REQUEST_REJECTED",
    0x010c_u64 => "H3_REQUEST_CANCELLED",
    0x010d_u64 => "H3_REQUEST_INCOMPLETE",
    0x010e_u64 => "H3_MESSAGE_ERROR",
    0x010f_u64 => "H3_CONNECT_ERROR",
    0x0110_u64 => "H3_VERSION_FALLBACK",
    0x0200_u64 => "QPACK_DECOMPRESSION_FAILED",
    0x0201_u64 => "QPACK_ENCODER_STREAM_ERROR",
    0x0202_u64 => "QPACK_DECODER_STREAM_ERROR",
  }

  # RFC 8446 §6 — the alerts a failed handshake actually produces.
  TLS_ALERTS = {
     10_u8 => "unexpected_message",
     20_u8 => "bad_record_mac",
     40_u8 => "handshake_failure",
     42_u8 => "bad_certificate",
     43_u8 => "unsupported_certificate",
     44_u8 => "certificate_revoked",
     45_u8 => "certificate_expired",
     46_u8 => "certificate_unknown",
     47_u8 => "illegal_parameter",
     48_u8 => "unknown_ca",
     49_u8 => "access_denied",
     50_u8 => "decode_error",
     51_u8 => "decrypt_error",
     70_u8 => "protocol_version",
     71_u8 => "insufficient_security",
     80_u8 => "internal_error",
     86_u8 => "inappropriate_fallback",
    109_u8 => "missing_extension",
    110_u8 => "unsupported_extension",
    112_u8 => "unrecognized_name",
    115_u8 => "unknown_psk_identity",
    116_u8 => "certificate_required",
    120_u8 => "no_application_protocol",
  }

  def self.transport_error_name(code : UInt64) : String
    if name = TRANSPORT_ERRORS[code]?
      return name
    end
    # RFC 9001 §4.8: a TLS alert travels as CRYPTO_ERROR, 0x0100 + the alert.
    if 0x0100_u64 <= code <= 0x01ff_u64
      return "CRYPTO_ERROR (TLS alert #{alert_name((code & 0xff).to_u8)})"
    end
    "0x#{code.to_s(16)}"
  end

  def self.h3_error_name(code : UInt64) : String
    H3_ERRORS[code]? || "0x#{code.to_s(16)}"
  end

  def self.alert_name(alert : UInt8) : String
    TLS_ALERTS[alert]? || alert.to_s
  end

  {% unless flag?(:without_http3) %}
    @@crypto_ready = false

    # `ngtcp2_crypto_ossl_init` registers the adapter's ex-data index. Once per process.
    def self.init_crypto : Nil
      return if @@crypto_ready
      raise Error.new(:tls, "ngtcp2_crypto_ossl_init failed") unless LibNgtcp2Crypto.ossl_init == 0
      @@crypto_ready = true
    end

    def self.strerror(code : Int) : String
      String.new(LibNgtcp2.strerror(code.to_i32))
    end

    def self.cid_bytes(cid : LibNgtcp2::Cid) : Bytes
      cid.data.to_slice[0, cid.datalen].dup
    end

    # The callbacks struct version to hand the linked ngtcp2: V4 where it exists, else V1
    # (see `LibNgtcp2::Callbacks`). Asked of the library at run time, because the one a
    # packaged gori was compiled against and the one it finds installed need not be the same.
    class_getter callbacks_version : Int32 do
      linked = LibNgtcp2.version(0).value.version_num
      linked >= LibNgtcp2::CALLBACKS_V4_SINCE ? LibNgtcp2::CALLBACKS_V4 : LibNgtcp2::CALLBACKS_V1
    end

    # Whether a peer's STOP_SENDING reaches gori with its error code (`callbacks_version`).
    def self.reports_stop_sending? : Bool
      callbacks_version >= LibNgtcp2::CALLBACKS_V4
    end

    # The library versions linked in, for `gori --version`-style diagnostics.
    def self.versions : {String, String}
      {String.new(LibNgtcp2.version(0).value.version_str), String.new(LibNghttp3.version(0).value.version_str)}
    end
  {% end %}
end
