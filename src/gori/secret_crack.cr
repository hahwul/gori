require "json"
require "openssl/hmac"
require "./error"
require "./fuzz/payload"

module Gori::SecretCrack
  # Inline candidates precede the lazy file; WordlistFile owns saved-name resolution.
  record Candidates, inline : Array(String), wordlist : String? = nil do
    def each(& : String ->) : Nil
      inline.each { |candidate| yield candidate }
      if path = wordlist
        Fuzz::WordlistFile.new(path).each { |candidate| yield candidate }
      end
    end
  end

  record Result, secret : String?, tried : Int64, stopped : Bool = false do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "found", !secret.nil?
        json.field "secret", secret if secret
        json.field "tried", tried
      end
    end
  end

  # HMAC over one digest context, kept for a whole search. `OpenSSL::HMAC.digest` sets up a MAC
  # per call, which is ~80% of a candidate on OpenSSL 3+ (`bench/secret_crack_bench.cr`), and
  # allocates its result. Here every result is the SAME buffer: the next call overwrites it.
  class Hmac
    # Frees the context with the block, not with a later GC: Probe opens one per session token.
    def self.open(algorithm : OpenSSL::Algorithm, &)
      hmac = new(algorithm)
      begin
        yield hmac
      ensure
        hmac.free
      end
    end

    @md : LibCrypto::EVP_MD
    @ctx : LibCrypto::EVP_MD_CTX
    @pad : Bytes
    @out : Bytes

    private def initialize(algorithm : OpenSSL::Algorithm)
      @md = algorithm.to_evp
      @pad = Bytes.new(LibCrypto.evp_md_block_size(@md))
      @out = Bytes.new(LibCrypto.evp_md_size(@md))
      @ctx = LibCrypto.evp_md_ctx_new
      raise Gori::Error.new("EVP_MD_CTX_new failed") if @ctx.null?
      return if LibCrypto.evp_digestinit_ex(@ctx, @md, nil) == 1
      free
      raise Gori::Error.new("OpenSSL refused the digest")
    end

    protected def free : Nil
      LibCrypto.evp_md_ctx_free(@ctx)
      @ctx = LibCrypto::EVP_MD_CTX.null
    end

    # `key` may be an earlier result: it is folded into the pad before the buffer is written.
    def digest(key : Bytes, data : Bytes) : Bytes
      key = hash(key) if key.size > @pad.size
      @pad.fill(0x36_u8)
      key.each_with_index { |byte, i| @pad.unsafe_put(i, byte ^ 0x36_u8) }
      hash(@pad, data)
      @pad.map!(&.^(0x6a_u8)) # 0x36 ^ 0x5c
      hash(@pad, @out)
    end

    # The plain digest of `parts` joined.
    def hash(*parts : Bytes) : Bytes
      ok = LibCrypto.evp_digestinit_ex(@ctx, reused_md, nil) == 1
      parts.each { |part| ok &&= LibCrypto.evp_digestupdate(@ctx, part, part.size) == 1 }
      ok &&= LibCrypto.evp_digestfinal_ex(@ctx, @out, nil) == 1
      raise Gori::Error.new("OpenSSL digest failed") unless ok
      @out
    end

    # Null keeps the digest OpenSSL 3+ has already fetched; naming it again fetches it again.
    # OpenSSL 1.1 and LibreSSL dereference the null instead, and reuse a digest named twice.
    private def reused_md : LibCrypto::EVP_MD
      {% if compare_versions(LibCrypto::OPENSSL_VERSION, "3.0.0") >= 0 %}
        Pointer(Void).null.as(LibCrypto::EVP_MD)
      {% else %}
        @md
      {% end %}
    end
  end

  # The longest a search holds the thread. One proxied request wakes several fibers in turn, and
  # each of them can wait a whole slice.
  SLICE      = 2.milliseconds
  MAX_STRIDE = 64

  # The first of `secrets` for which the block gives `signature`. Stop is asked before each
  # candidate, so also right after a yield. The clock is read once per stride, since a read is a
  # fifth of a cheap candidate; the stride falls back to one where a large signing input (or a
  # slow read) makes the candidates expensive.
  def self.search(secrets, signature : T, stop : Proc(Bool)? = nil, & : String -> T) : Result forall T
    tried = 0_i64
    due = stride = 1_i64
    yielded = read_at = Time.instant
    secrets.each do |candidate|
      if tried >= due
        now = Time.instant
        stride = (now - read_at) * 8 < SLICE ? {stride * 2, MAX_STRIDE.to_i64}.min : 1_i64
        if now - yielded >= SLICE
          Fiber.yield
          now = yielded = Time.instant
        end
        read_at = now
        due = tried + stride
      end
      return Result.new(nil, tried, stopped: true) if stop.try(&.call)
      tried += 1
      return Result.new(candidate, tried) if yield(candidate) == signature
    end
    Result.new(nil, tried, stopped: !!stop.try(&.call))
  end
end
