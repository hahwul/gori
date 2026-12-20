require "openssl"
require "socket"
require "../tls/ffi"

# FFI to the two C libraries HTTP/3 rides on (#825):
#
# * **ngtcp2** — the QUIC transport (RFC 9000/9001/9002), plus `libngtcp2_crypto_ossl`, its
#   adapter onto the OpenSSL gori already links (`SSL_set_quic_tls_cbs`, OpenSSL 3.5+).
# * **nghttp3** — used for its QPACK codec ONLY (`nghttp3_qpack_*`). The HTTP/3 framing layer
#   is gori's own (`Proxy::H3::Frame`), for the reason the HTTP/2 one is: `nghttp3_conn`
#   enforces HTTP messaging on what it receives and has no switch for it. It drops a `host`
#   field it dislikes without a trace (`NGHTTP3_ERR_REMOVE_HTTP_HEADER`) and resets a stream
#   over a duplicate `content-length`, and those are exactly the messages an intercepting
#   proxy exists to show (P7). See DESIGN.md §7, 2026-12-19.
#
# ## Struct versions are pinned to V1 on purpose
#
# ngtcp2 grows `ngtcp2_settings` / `ngtcp2_callbacks` by appending fields and has the caller
# pass the struct version it was compiled against (`*_versioned`). A C program gets that
# number from the header it built with; a binding has no header, so the number and the layout
# below are one decision. V1 is the layout every ngtcp2 1.x understands, and nothing gori
# needs lives in a later one. Passing a NEWER version than the linked library knows aborts
# inside the library, which is the failure the Intel macOS runner hit in #825 when headers
# and archive disagreed. `scripts/quic_abi_check.sh` compares these layouts against the
# installed headers.
#
# Build without both libraries with `-Dwithout_http3`; `Quic::AVAILABLE` is then false and
# every HTTP/3 entry point reports itself as not built in.
module Gori::Proxy::Quic
  # Whether this binary can speak QUIC at all.
  AVAILABLE = {{ !flag?(:without_http3) }}

  # Why not, for a surface that has to say so. nil when it can.
  def self.unavailable_reason : String?
    return nil if AVAILABLE
    "this gori was built with -Dwithout_http3, so ngtcp2 and nghttp3 are not linked in"
  end
end

{% unless flag?(:without_http3) %}
  {% if compare_versions(LibSSL::OPENSSL_VERSION, "3.5.0") < 0 || LibSSL::LIBRESSL_VERSION != "0.0.0" %}
    {% raise "HTTP/3 needs OpenSSL 3.5 or newer (found #{LibSSL::OPENSSL_VERSION.id}): " \
             "ngtcp2's OpenSSL adapter uses SSL_set_quic_tls_cbs. Build with -Dwithout_http3 to leave HTTP/3 out." %}
  {% end %}

  # The names are what MSVC links (`ngtcp2.lib`); it ignores pkg-config.
  @[Link("ngtcp2", pkg_config: "libngtcp2")]
  lib LibNgtcp2
    alias Int = LibC::Int
    alias SizeT = LibC::SizeT
    # `ngtcp2_ssize` is `ptrdiff_t`. Crystal's Windows LibC has no `SSizeT`;
    # `IntPtrT` is that width there. A `-Dwithout_http3` build never reaches this.
    {% if flag?(:win32) %}
      alias SSizeT = LibC::IntPtrT
      # Winsock's socklen_t is int; Crystal's Windows LibC has no SocklenT.
      alias Socklen = LibC::Int
    {% else %}
      alias SSizeT = LibC::SSizeT
      alias Socklen = LibC::SocklenT
    {% end %}
    alias Tstamp = UInt64
    alias Duration = UInt64
    alias Conn = Void*

    MAX_CIDLEN                = 20
    STATELESS_RESET_TOKENLEN  = 16
    PROTO_VER_V1              = 0x00000001_u32
    MAX_UDP_PAYLOAD_SIZE      = 1200
    MAX_PMTUD_UDP_PAYLOAD_SIZE = 1452

    CALLBACKS_V1        = 1
    CALLBACKS_V4        = 4
    # The first ngtcp2 whose callbacks struct has `recv_stop_sending` (NGTCP2_CALLBACKS_V4).
    CALLBACKS_V4_SINCE  = 0x011800
    SETTINGS_V1         = 1
    TRANSPORT_PARAMS_V1 = 1
    PKT_INFO_V1         = 1

    ERR_INVALID_ARGUMENT     = -201
    ERR_NOBUF                = -202
    ERR_PROTO                = -203
    ERR_STREAM_ID_BLOCKED    = -206
    ERR_STREAM_DATA_BLOCKED  = -208
    ERR_STREAM_SHUT_WR       = -219
    ERR_STREAM_NOT_FOUND     = -220
    ERR_VERSION_NEGOTIATION  = -235
    ERR_CLOSING              = -223
    ERR_DRAINING             = -224
    ERR_CRYPTO               = -213
    ERR_WRITE_MORE           = -230
    ERR_RETRY                = -231
    ERR_DROP_CONN            = -232
    ERR_HANDSHAKE_TIMEOUT    = -236
    ERR_IDLE_CLOSE           = -238
    ERR_CALLBACK_FAILURE     = -502

    WRITE_STREAM_FLAG_NONE = 0x00_u32
    WRITE_STREAM_FLAG_MORE = 0x01_u32
    WRITE_STREAM_FLAG_FIN  = 0x02_u32

    STREAM_DATA_FLAG_FIN  = 0x01_u32
    STREAM_DATA_FLAG_0RTT = 0x02_u32

    STREAM_CLOSE_FLAG_APP_ERROR_CODE_SET = 0x01_u32

    CCERR_TYPE_TRANSPORT           = 0
    CCERR_TYPE_APPLICATION         = 1
    CCERR_TYPE_VERSION_NEGOTIATION = 2
    CCERR_TYPE_IDLE_CLOSE          = 3
    CCERR_TYPE_DROP_CONN           = 4
    CCERR_TYPE_RETRY               = 5

    CC_ALGO_CUBIC = 1

    struct Cid
      datalen : SizeT
      data : UInt8[20]
    end

    struct Vec
      base : UInt8*
      len : SizeT
    end

    struct Addr
      addr : LibC::Sockaddr*
      addrlen : Socklen
    end

    struct Path
      local : Addr
      remote : Addr
      user_data : Void*
    end

    union SockaddrUnion
      sa : LibC::Sockaddr
      in : LibC::SockaddrIn
      in6 : LibC::SockaddrIn6
    end

    struct PathStorage
      path : Path
      local_addrbuf : SockaddrUnion
      remote_addrbuf : SockaddrUnion
    end

    # `NGTCP2_ALIGN(8) struct { uint8_t ecn; }` — one byte, padded and aligned to eight. A
    # UInt64 gives the same size and alignment; ECN (always 0 here) is its low byte.
    struct PktInfo
      raw : UInt64
    end

    struct PktHd
      dcid : Cid
      scid : Cid
      pkt_num : Int64
      token : UInt8*
      tokenlen : SizeT
      pkt_numlen : SizeT
      len : SizeT
      version : UInt32
      type : UInt8
      flags : UInt8
    end

    struct VersionCid
      version : UInt32
      dcid : UInt8*
      dcidlen : SizeT
      scid : UInt8*
      scidlen : SizeT
    end

    struct Ccerr
      type : Int
      error_code : UInt64
      frame_type : UInt64
      reason : UInt8*
      reasonlen : SizeT
    end

    struct Info
      age : Int
      version_num : Int
      version_str : LibC::Char*
    end

    struct PreferredAddr
      cid : Cid
      ipv4 : LibC::SockaddrIn
      ipv6 : LibC::SockaddrIn6
      ipv4_present : UInt8
      ipv6_present : UInt8
      stateless_reset_token : UInt8[16]
    end

    struct VersionInfo
      chosen_version : UInt32
      available_versions : UInt8*
      available_versionslen : SizeT
    end

    # NGTCP2_TRANSPORT_PARAMS_V1 — the only version there is.
    struct TransportParams
      preferred_addr : PreferredAddr
      original_dcid : Cid
      initial_scid : Cid
      retry_scid : Cid
      initial_max_stream_data_bidi_local : UInt64
      initial_max_stream_data_bidi_remote : UInt64
      initial_max_stream_data_uni : UInt64
      initial_max_data : UInt64
      initial_max_streams_bidi : UInt64
      initial_max_streams_uni : UInt64
      max_idle_timeout : Duration
      max_udp_payload_size : UInt64
      active_connection_id_limit : UInt64
      ack_delay_exponent : UInt64
      max_ack_delay : Duration
      max_datagram_frame_size : UInt64
      stateless_reset_token_present : UInt8
      disable_active_migration : UInt8
      original_dcid_present : UInt8
      initial_scid_present : UInt8
      retry_scid_present : UInt8
      preferred_addr_present : UInt8
      stateless_reset_token : UInt8[16]
      grease_quic_bit : UInt8
      version_info : VersionInfo
      version_info_present : UInt8
    end

    struct RandCtx
      native_handle : Void*
    end

    # NGTCP2_SETTINGS_V1: the fields up to `initial_pkt_num`. Later versions append.
    struct Settings
      qlog_write : Void*
      cc_algo : Int
      initial_ts : Tstamp
      initial_rtt : Duration
      log_printf : Void*
      max_tx_udp_payload_size : SizeT
      token : UInt8*
      tokenlen : SizeT
      token_type : Int
      rand_ctx : RandCtx
      max_window : UInt64
      max_stream_window : UInt64
      ack_thresh : SizeT
      no_tx_udp_payload_size_shaping : UInt8
      handshake_timeout : Duration
      preferred_versions : UInt32*
      preferred_versionslen : SizeT
      available_versions : UInt32*
      available_versionslen : SizeT
      original_version : UInt32
      no_pmtud : UInt8
      initial_pkt_num : UInt32
    end

    # NGTCP2_CALLBACKS_V4: forty-six function pointers, in header order. Held as `Void*` so a C
    # helper from libngtcp2_crypto and a Crystal proc are assigned the same way.
    #
    # Every version of this struct is a prefix of the next, and the library copies only as
    # many bytes as the version it is told (`ngtcp2_callbackslen_version`). So one layout
    # serves two: `Conn` passes CALLBACKS_V4 to an ngtcp2 that has it and CALLBACKS_V1, the
    # first forty, to one that does not (`Quic.callbacks_version`). The only thing V4 is
    # wanted for is `recv_stop_sending` — before it, a peer's STOP_SENDING reached the
    # application as nothing but a write that stopped being accepted.
    struct Callbacks
      client_initial : Void*
      recv_client_initial : Void*
      recv_crypto_data : Void*
      handshake_completed : Void*
      recv_version_negotiation : Void*
      encrypt : Void*
      decrypt : Void*
      hp_mask : Void*
      recv_stream_data : Void*
      acked_stream_data_offset : Void*
      stream_open : Void*
      stream_close : Void*
      recv_stateless_reset : Void*
      recv_retry : Void*
      extend_max_local_streams_bidi : Void*
      extend_max_local_streams_uni : Void*
      rand : Void*
      get_new_connection_id : Void*
      remove_connection_id : Void*
      update_key : Void*
      path_validation : Void*
      select_preferred_addr : Void*
      stream_reset : Void*
      extend_max_remote_streams_bidi : Void*
      extend_max_remote_streams_uni : Void*
      extend_max_stream_data : Void*
      dcid_status : Void*
      handshake_confirmed : Void*
      recv_new_token : Void*
      delete_crypto_aead_ctx : Void*
      delete_crypto_cipher_ctx : Void*
      recv_datagram : Void*
      ack_datagram : Void*
      lost_datagram : Void*
      get_path_challenge_data : Void*
      stream_stop_sending : Void*
      version_negotiation : Void*
      recv_rx_key : Void*
      recv_tx_key : Void*
      tls_early_data_rejected : Void*
      # V2 (1.14.0)
      begin_path_validation : Void*
      # V3 (1.22.0): each replaces its unnumbered namesake when set. gori sets none.
      recv_stateless_reset2 : Void*
      get_new_connection_id2 : Void*
      dcid_status2 : Void*
      get_path_challenge_data2 : Void*
      # V4 (1.24.0)
      recv_stop_sending : Void*
    end

    fun version = ngtcp2_version(least_version : Int) : Info*
    fun strerror = ngtcp2_strerror(liberr : Int) : LibC::Char*
    fun err_is_fatal = ngtcp2_err_is_fatal(liberr : Int) : Int
    fun err_infer_quic_transport_error_code = ngtcp2_err_infer_quic_transport_error_code(liberr : Int) : UInt64

    fun settings_default = ngtcp2_settings_default_versioned(settings_version : Int, settings : Settings*)
    fun transport_params_default = ngtcp2_transport_params_default_versioned(version : Int, params : TransportParams*)

    fun pkt_decode_version_cid = ngtcp2_pkt_decode_version_cid(dest : VersionCid*, data : UInt8*,
                                                               datalen : SizeT, short_dcidlen : SizeT) : Int
    fun pkt_write_version_negotiation = ngtcp2_pkt_write_version_negotiation(
      dest : UInt8*, destlen : SizeT, unused_random : UInt8, dcid : UInt8*, dcidlen : SizeT,
      scid : UInt8*, scidlen : SizeT, sv : UInt32*, nsv : SizeT,
    ) : SSizeT
    fun pkt_write_stateless_reset = ngtcp2_pkt_write_stateless_reset(
      dest : UInt8*, destlen : SizeT, token : UInt8*, rand : UInt8*, randlen : SizeT,
    ) : SSizeT
    fun accept = ngtcp2_accept(dest : PktHd*, pkt : UInt8*, pktlen : SizeT) : Int

    fun conn_client_new = ngtcp2_conn_client_new_versioned(
      pconn : Conn*, dcid : Cid*, scid : Cid*, path : Path*, client_chosen_version : UInt32,
      callbacks_version : Int, callbacks : Callbacks*, settings_version : Int, settings : Settings*,
      transport_params_version : Int, params : TransportParams*, mem : Void*, user_data : Void*,
    ) : Int
    fun conn_server_new = ngtcp2_conn_server_new_versioned(
      pconn : Conn*, dcid : Cid*, scid : Cid*, path : Path*, client_chosen_version : UInt32,
      callbacks_version : Int, callbacks : Callbacks*, settings_version : Int, settings : Settings*,
      transport_params_version : Int, params : TransportParams*, mem : Void*, user_data : Void*,
    ) : Int
    fun conn_del = ngtcp2_conn_del(conn : Conn)

    fun conn_read_pkt = ngtcp2_conn_read_pkt_versioned(
      conn : Conn, path : Path*, pkt_info_version : Int, pi : PktInfo*, pkt : UInt8*,
      pktlen : SizeT, ts : Tstamp,
    ) : Int
    fun conn_writev_stream = ngtcp2_conn_writev_stream_versioned(
      conn : Conn, path : Path*, pkt_info_version : Int, pi : PktInfo*, dest : UInt8*,
      destlen : SizeT, pdatalen : SSizeT*, flags : UInt32, stream_id : Int64, datav : Vec*,
      datavcnt : SizeT, ts : Tstamp,
    ) : SSizeT
    fun conn_write_connection_close = ngtcp2_conn_write_connection_close_versioned(
      conn : Conn, path : Path*, pkt_info_version : Int, pi : PktInfo*, dest : UInt8*,
      destlen : SizeT, ccerr : Ccerr*, ts : Tstamp,
    ) : SSizeT

    fun conn_get_expiry = ngtcp2_conn_get_expiry(conn : Conn) : Tstamp
    fun conn_handle_expiry = ngtcp2_conn_handle_expiry(conn : Conn, ts : Tstamp) : Int
    fun conn_update_pkt_tx_time = ngtcp2_conn_update_pkt_tx_time(conn : Conn, ts : Tstamp)
    fun conn_get_send_quantum = ngtcp2_conn_get_send_quantum(conn : Conn) : SizeT
    fun conn_get_max_tx_udp_payload_size = ngtcp2_conn_get_max_tx_udp_payload_size(conn : Conn) : SizeT
    fun conn_get_handshake_completed = ngtcp2_conn_get_handshake_completed(conn : Conn) : Int
    fun conn_in_closing_period = ngtcp2_conn_in_closing_period(conn : Conn) : Int
    fun conn_in_draining_period = ngtcp2_conn_in_draining_period(conn : Conn) : Int
    fun conn_get_ccerr = ngtcp2_conn_get_ccerr(conn : Conn) : Ccerr*
    fun conn_get_tls_alert = ngtcp2_conn_get_tls_alert(conn : Conn) : UInt8
    fun conn_get_negotiated_version = ngtcp2_conn_get_negotiated_version(conn : Conn) : UInt32

    fun conn_open_bidi_stream = ngtcp2_conn_open_bidi_stream(conn : Conn, pstream_id : Int64*, stream_user_data : Void*) : Int
    fun conn_open_uni_stream = ngtcp2_conn_open_uni_stream(conn : Conn, pstream_id : Int64*, stream_user_data : Void*) : Int
    fun conn_shutdown_stream = ngtcp2_conn_shutdown_stream(conn : Conn, flags : UInt32, stream_id : Int64, app_error_code : UInt64) : Int
    fun conn_shutdown_stream_write = ngtcp2_conn_shutdown_stream_write(conn : Conn, flags : UInt32, stream_id : Int64, app_error_code : UInt64) : Int
    fun conn_shutdown_stream_read = ngtcp2_conn_shutdown_stream_read(conn : Conn, flags : UInt32, stream_id : Int64, app_error_code : UInt64) : Int
    fun conn_extend_max_stream_offset = ngtcp2_conn_extend_max_stream_offset(conn : Conn, stream_id : Int64, datalen : UInt64) : Int
    fun conn_extend_max_offset = ngtcp2_conn_extend_max_offset(conn : Conn, datalen : UInt64)
    fun conn_extend_max_streams_bidi = ngtcp2_conn_extend_max_streams_bidi(conn : Conn, n : SizeT)
    fun conn_extend_max_streams_uni = ngtcp2_conn_extend_max_streams_uni(conn : Conn, n : SizeT)
    fun conn_get_streams_bidi_left = ngtcp2_conn_get_streams_bidi_left(conn : Conn) : UInt64
    fun conn_get_max_data_left = ngtcp2_conn_get_max_data_left(conn : Conn) : UInt64

    fun conn_get_scid = ngtcp2_conn_get_scid(conn : Conn, dest : Cid*) : SizeT
    fun conn_get_dcid = ngtcp2_conn_get_dcid(conn : Conn) : Cid*
    fun conn_get_client_initial_dcid = ngtcp2_conn_get_client_initial_dcid(conn : Conn) : Cid*
    fun conn_get_remote_transport_params = ngtcp2_conn_get_remote_transport_params(conn : Conn) : TransportParams*

    fun conn_set_tls_native_handle = ngtcp2_conn_set_tls_native_handle(conn : Conn, tls_native_handle : Void*)
    fun conn_set_keep_alive_timeout = ngtcp2_conn_set_keep_alive_timeout(conn : Conn, timeout : Duration)

    fun path_storage_zero = ngtcp2_path_storage_zero(ps : PathStorage*)
    fun is_bidi_stream = ngtcp2_is_bidi_stream(stream_id : Int64) : Int

    fun ccerr_default = ngtcp2_ccerr_default(ccerr : Ccerr*)
    fun ccerr_set_transport_error = ngtcp2_ccerr_set_transport_error(ccerr : Ccerr*, error_code : UInt64, reason : UInt8*, reasonlen : SizeT)
    fun ccerr_set_liberr = ngtcp2_ccerr_set_liberr(ccerr : Ccerr*, liberr : Int, reason : UInt8*, reasonlen : SizeT)
    fun ccerr_set_tls_alert = ngtcp2_ccerr_set_tls_alert(ccerr : Ccerr*, tls_alert : UInt8, reason : UInt8*, reasonlen : SizeT)
    fun ccerr_set_application_error = ngtcp2_ccerr_set_application_error(ccerr : Ccerr*, error_code : UInt64, reason : UInt8*, reasonlen : SizeT)
  end

  # ngtcp2's OpenSSL adapter. `libngtcp2_crypto_ossl` carries both the backend-neutral
  # `ngtcp2_crypto_*` helpers and the `ngtcp2_crypto_ossl_*` functions.
  @[Link("ngtcp2_crypto_ossl", pkg_config: "libngtcp2_crypto_ossl")]
  lib LibNgtcp2Crypto
    alias Int = LibC::Int
    alias SizeT = LibC::SizeT
    {% if flag?(:win32) %}
      alias SSizeT = LibC::IntPtrT
    {% else %}
      alias SSizeT = LibC::SSizeT
    {% end %}

    # `get_conn` is called by the adapter's TLS callbacks to find the connection an `SSL*`
    # belongs to; `SSL_set_app_data(ssl, conn_ref)` is how it is found.
    struct ConnRef
      get_conn : Void*
      user_data : Void*
    end

    fun ossl_init = ngtcp2_crypto_ossl_init : Int
    fun ossl_ctx_new = ngtcp2_crypto_ossl_ctx_new(pctx : Void**, ssl : LibSSL::SSL) : Int
    fun ossl_ctx_del = ngtcp2_crypto_ossl_ctx_del(ctx : Void*)
    fun ossl_configure_client_session = ngtcp2_crypto_ossl_configure_client_session(ssl : LibSSL::SSL) : Int
    fun ossl_configure_server_session = ngtcp2_crypto_ossl_configure_server_session(ssl : LibSSL::SSL) : Int

    # Taken by address into `LibNgtcp2::Callbacks`, never called from Crystal — so the
    # signatures are deliberately empty: only the symbol matters.
    fun client_initial_cb = ngtcp2_crypto_client_initial_cb
    fun recv_client_initial_cb = ngtcp2_crypto_recv_client_initial_cb
    fun recv_crypto_data_cb = ngtcp2_crypto_recv_crypto_data_cb
    fun encrypt_cb = ngtcp2_crypto_encrypt_cb
    fun decrypt_cb = ngtcp2_crypto_decrypt_cb
    fun hp_mask_cb = ngtcp2_crypto_hp_mask_cb
    fun recv_retry_cb = ngtcp2_crypto_recv_retry_cb
    fun update_key_cb = ngtcp2_crypto_update_key_cb
    fun delete_crypto_aead_ctx_cb = ngtcp2_crypto_delete_crypto_aead_ctx_cb
    fun delete_crypto_cipher_ctx_cb = ngtcp2_crypto_delete_crypto_cipher_ctx_cb
    fun get_path_challenge_data_cb = ngtcp2_crypto_get_path_challenge_data_cb
    fun version_negotiation_cb = ngtcp2_crypto_version_negotiation_cb

    fun generate_stateless_reset_token = ngtcp2_crypto_generate_stateless_reset_token(
      token : UInt8*, secret : UInt8*, secretlen : SizeT, cid : LibNgtcp2::Cid*,
    ) : Int
  end

  # The QPACK half of nghttp3 — see the note at the top for why not `nghttp3_conn`.
  @[Link("nghttp3", pkg_config: "libnghttp3")]
  {% if flag?(:win32) %}
    # vcpkg ships nghttp3's structured-field parser as its own static archive.
    @[Link("sfparse")]
  {% end %}
  lib LibNghttp3
    alias Int = LibC::Int
    alias SizeT = LibC::SizeT
    {% if flag?(:win32) %}
      alias SSizeT = LibC::IntPtrT
    {% else %}
      alias SSizeT = LibC::SSizeT
    {% end %}
    alias Encoder = Void*
    alias Decoder = Void*
    alias StreamContext = Void*
    alias Rcbuf = Void*

    NV_FLAG_NONE          = 0x00_u8
    NV_FLAG_NEVER_INDEX   = 0x01_u8
    NV_FLAG_NO_COPY_NAME  = 0x02_u8
    NV_FLAG_NO_COPY_VALUE = 0x04_u8

    QPACK_DECODE_FLAG_EMIT    = 0x01_u8
    QPACK_DECODE_FLAG_FINAL   = 0x02_u8
    QPACK_DECODE_FLAG_BLOCKED = 0x04_u8

    struct Info
      age : Int
      version_num : Int
      version_str : LibC::Char*
    end

    struct Vec
      base : UInt8*
      len : SizeT
    end

    # `nghttp3_buf`: `{begin, end, pos, last}`. The first two are Crystal keywords, hence the
    # names; the layout is what matters.
    struct Buf
      start : UInt8*
      limit : UInt8*
      pos : UInt8*
      last : UInt8*
    end

    struct Nv
      name : UInt8*
      value : UInt8*
      namelen : SizeT
      valuelen : SizeT
      flags : UInt8
    end

    struct QpackNv
      name : Rcbuf
      value : Rcbuf
      token : Int32
      flags : UInt8
    end

    fun version = nghttp3_version(least_version : Int) : Info*
    fun strerror = nghttp3_strerror(liberr : Int) : LibC::Char*
    fun mem_default = nghttp3_mem_default : Void*

    fun rcbuf_get_buf = nghttp3_rcbuf_get_buf(rcbuf : Rcbuf) : Vec
    fun rcbuf_decref = nghttp3_rcbuf_decref(rcbuf : Rcbuf)

    fun buf_init = nghttp3_buf_init(buf : Buf*)
    fun buf_free = nghttp3_buf_free(buf : Buf*, mem : Void*)
    fun buf_len = nghttp3_buf_len(buf : Buf*) : SizeT

    fun qpack_encoder_new = nghttp3_qpack_encoder_new(pencoder : Encoder*, hard_max_dtable_capacity : SizeT, mem : Void*) : Int
    fun qpack_encoder_del = nghttp3_qpack_encoder_del(encoder : Encoder)
    fun qpack_encoder_encode = nghttp3_qpack_encoder_encode(
      encoder : Encoder, pbuf : Buf*, rbuf : Buf*, ebuf : Buf*, stream_id : Int64, nva : Nv*, nvlen : SizeT,
    ) : Int
    fun qpack_encoder_read_decoder = nghttp3_qpack_encoder_read_decoder(encoder : Encoder, src : UInt8*, srclen : SizeT) : SSizeT
    fun qpack_encoder_set_max_dtable_capacity = nghttp3_qpack_encoder_set_max_dtable_capacity(encoder : Encoder, cap : SizeT)
    fun qpack_encoder_set_max_blocked_streams = nghttp3_qpack_encoder_set_max_blocked_streams(encoder : Encoder, n : SizeT)

    fun qpack_stream_context_new = nghttp3_qpack_stream_context_new(psctx : StreamContext*, stream_id : Int64, mem : Void*) : Int
    fun qpack_stream_context_del = nghttp3_qpack_stream_context_del(sctx : StreamContext)

    fun qpack_decoder_new = nghttp3_qpack_decoder_new(
      pdecoder : Decoder*, hard_max_dtable_capacity : SizeT, max_blocked_streams : SizeT, mem : Void*,
    ) : Int
    fun qpack_decoder_del = nghttp3_qpack_decoder_del(decoder : Decoder)
    fun qpack_decoder_read_encoder = nghttp3_qpack_decoder_read_encoder(decoder : Decoder, src : UInt8*, srclen : SizeT) : SSizeT
    fun qpack_decoder_read_request = nghttp3_qpack_decoder_read_request(
      decoder : Decoder, sctx : StreamContext, nv : QpackNv*, pflags : UInt8*, src : UInt8*, srclen : SizeT, fin : Int,
    ) : SSizeT
    fun qpack_decoder_get_decoder_streamlen = nghttp3_qpack_decoder_get_decoder_streamlen(decoder : Decoder) : SizeT
    fun qpack_decoder_write_decoder = nghttp3_qpack_decoder_write_decoder(decoder : Decoder, dbuf : Buf*)
    fun qpack_decoder_cancel_stream = nghttp3_qpack_decoder_cancel_stream(decoder : Decoder, stream_id : Int64) : Int
  end

  # The handful of libssl entry points QUIC needs that the stdlib binding does not declare.
  lib LibSSL
    fun gori_ssl_set_ex_data = SSL_set_ex_data(ssl : SSL, idx : LibC::Int, data : Void*) : LibC::Int
    fun gori_ssl_get_ex_data = SSL_get_ex_data(ssl : SSL, idx : LibC::Int) : Void*
    fun gori_ssl_set_connect_state = SSL_set_connect_state(ssl : SSL)
    fun gori_ssl_set_accept_state = SSL_set_accept_state(ssl : SSL)
    fun gori_ssl_set_alpn_protos = SSL_set_alpn_protos(ssl : SSL, protos : UInt8*, len : LibC::UInt) : LibC::Int
    fun gori_ssl_get_verify_result = SSL_get_verify_result(ssl : SSL) : LibC::Long
    fun gori_ssl_use_certificate = SSL_use_certificate(ssl : SSL, x : LibCrypto::X509) : LibC::Int
    fun gori_ssl_use_privatekey = SSL_use_PrivateKey(ssl : SSL, pkey : LibCrypto::EVP_PKEY) : LibC::Int
    fun gori_ssl_ctx_set_cert_cb = SSL_CTX_set_cert_cb(ctx : SSLContext, cb : (SSL, Void*) -> LibC::Int, arg : Void*)
    fun gori_ssl_ctx_set_max_early_data = SSL_CTX_set_max_early_data(ctx : SSLContext, max : UInt32) : LibC::Int
  end

  lib LibCrypto
    fun gori_x509_verify_cert_error_string = X509_verify_cert_error_string(n : LibC::Long) : LibC::Char*
  end
{% end %}
