require "base64"
require "./rule"

module Gori
  module Probe
    module Passive
      # An NTLM challenge that names the server's Windows domain and hosts (category "infoleak").
      # The type-2 CHALLENGE message an NTLM or Negotiate endpoint sends back carries a
      # target-info list (MS-NLMP §2.2.1.2, §2.2.2.1): the NetBIOS and DNS names of the computer,
      # its domain and its forest. Older servers, Squid's fake-auth helper and embedded devices
      # send only a TargetName. Any client that starts a handshake gets them, with no
      # credentials, so an internet-facing Exchange, ADFS or IIS endpoint hands out the internal
      # Active Directory layout.
      #
      # Signals, all required:
      #   * a `WWW-Authenticate` challenge, in any header line and any position of a comma list,
      #     whose scheme is `NTLM` or `Negotiate` with a Base64 token;
      #   * the decoded token holds the `NTLMSSP\0` signature, either at its start or wrapped in
      #     SPNEGO (offsets are relative to the signature, so no ASN.1 parse is needed);
      #   * message type 2, and names read from its target-info AV pairs, or failing those from
      #     its TargetName (UTF-16LE or OEM by negotiate flag bit 0). Every buffer lies inside
      #     the blob and the AV pairs walk cleanly to their terminator.
      #
      # Refused look-alikes: a `Proxy-Authenticate` challenge (a 407 is an intermediary's,
      # usually the operator's own upstream proxy, so its names are not the target's), a bare
      # `NTLM`/`Negotiate` offer (the first 401, before any handshake), a type-1 or type-3
      # message, a Kerberos token (no NTLMSSP signature), a blob whose target info, TargetName
      # or any AV pair runs past the end (the whole message is dropped, not half-read), a
      # challenge with no name at all, and invalid Base64. Evidence is the names, which are not
      # secrets; the challenge nonce is never copied.
      class NtlmInfoLeak < Rule
        def info : RuleInfo
          RuleInfo.new("ntlm_info_leak", "NTLM challenge discloses internal names",
            "Decodes an NTLM type-2 challenge in WWW-Authenticate and reports the Windows domain, computer and forest names it discloses.",
            Category::INFOLEAK)
        end

        SIGNATURE = "NTLMSSP\0".to_slice
        # A real challenge is a few hundred bytes; this bounds the decode of a hostile header.
        MAX_TOKEN = 8 * 1024
        MAX_PAIRS = 32
        # Challenges looked at in one answer; a server sends one. Base64 raises on what is no token,
        # and nine thousand of those took most of a second.
        MAX_TOKENS = 8

        NEGOTIATE_UNICODE     = 0x00000001_i64
        NEGOTIATE_TARGET_INFO = 0x00800000_i64
        TARGET_TYPES          = { {0x00010000_i64, "Target domain"}, {0x00020000_i64, "Target server"} }

        AV_LABELS = {1 => "NetBIOS computer", 2 => "NetBIOS domain", 3 => "DNS computer",
                     4 => "DNS domain", 5 => "DNS tree"}

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          headers = resp.headers
          return unless headers.has?("WWW-Authenticate")
          tried = 0
          headers.get_all("WWW-Authenticate").each do |value|
            value.split(',') do |challenge|
              next unless token = ntlm_token(challenge)
              return if (tried += 1) > MAX_TOKENS
              next unless names = challenge_names(token)
              acc << Detection.new("ntlm_info_leak", Category::INFOLEAK, ctx.host, ctx.url,
                "NTLM challenge discloses internal names", Store::Severity::Low,
                evidence_text(names.join("; "), 240), ctx.fid)
              return
            end
          end
        end

        # The Base64 token of an `NTLM <token>` / `Negotiate <token>` challenge.
        private def ntlm_token(challenge : String) : String?
          scheme, _, token = challenge.strip.partition(' ')
          return unless scheme.compare("NTLM", case_insensitive: true) == 0 ||
                        scheme.compare("Negotiate", case_insensitive: true) == 0
          token = token.strip
          return if token.empty? || token.bytesize > MAX_TOKEN
          token if token.each_byte.all? { |b| b.unsafe_chr.ascii_alphanumeric? || b == '+'.ord || b == '/'.ord || b == '='.ord }
        end

        # "label value" for each name in a type-2 message's target info; nil when the token is
        # not one, or any length in it lies.
        private def challenge_names(token : String) : Array(String)?
          blob = Base64.decode(token)
          return unless start = signature_at(blob)
          msg = blob[start..]
          return unless msg.size >= 32 && u32(msg, 8) == 2
          flags = u32(msg, 20)
          names = [] of String
          if flags & NEGOTIATE_TARGET_INFO != 0
            return unless msg.size >= 48 && (info = buffer(msg, 40))
            names = av_names(info) || return
          end
          names = target_name(msg, flags) || return if names.empty?
          names unless names.empty?
        rescue Base64::Error
          nil
        end

        # The TargetName field (offset 12), labelled by the target-type flags; nil when its
        # length lies.
        private def target_name(msg : Bytes, flags : Int64) : Array(String)?
          raw = buffer(msg, 12) || return
          name = flags & NEGOTIATE_UNICODE != 0 ? utf16le(raw) : String.new(raw).scrub
          return [] of String if name.nil? || name.empty?
          label = TARGET_TYPES.find { |(bit, _)| flags & bit != 0 }.try(&.[1]) || "Target name"
          ["#{label} #{evidence_text(name)}"]
        end

        # A {length u16, max u16, offset u32} security buffer at `at`, or nil when it lies.
        private def buffer(msg : Bytes, at : Int32) : Bytes?
          len = u16(msg, at).to_i
          return Bytes.empty if len == 0
          offset = u32(msg, at + 4)
          return if offset > msg.size || len > msg.size - offset
          msg[offset.to_i, len]
        end

        private def signature_at(blob : Bytes) : Int32?
          return if blob.size < SIGNATURE.size
          (0..blob.size - SIGNATURE.size).find { |i| blob[i, SIGNATURE.size] == SIGNATURE }
        end

        # The AV pair list (MS-NLMP §2.2.2.1), which must end in MsvAvEOL inside its buffer.
        private def av_names(info : Bytes) : Array(String)?
          names = [] of String
          pos = 0
          MAX_PAIRS.times do
            return if pos + 4 > info.size
            id = u16(info, pos)
            len = u16(info, pos + 2).to_i
            return names if id == 0
            return if len > info.size - pos - 4
            if (label = AV_LABELS[id]?) && (name = utf16le(info[pos + 4, len])) && !name.empty?
              entry = "#{label} #{evidence_text(name)}"
              names << entry unless names.includes?(entry)
            end
            pos += 4 + len
          end
          nil
        end

        private def utf16le(bytes : Bytes) : String?
          return if bytes.size.odd?
          units = Slice(UInt16).new(bytes.size // 2) { |i| bytes[2 * i].to_u16 | (bytes[2 * i + 1].to_u16 << 8) }
          String.from_utf16(units)
        end

        private def u16(b : Bytes, at : Int32) : UInt16
          b[at].to_u16 | (b[at + 1].to_u16 << 8)
        end

        private def u32(b : Bytes, at : Int32) : Int64
          b[at].to_i64 | (b[at + 1].to_i64 << 8) | (b[at + 2].to_i64 << 16) | (b[at + 3].to_i64 << 24)
        end
      end
    end
  end
end
