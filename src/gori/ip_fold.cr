require "socket"

module Gori
  # The IPv4 address a host spelling dials, when it is one — so a scope rule, a bypass entry and
  # a request compare the ADDRESS rather than one of its many spellings. The resolver every dial
  # goes through reads more than the dotted quad: a bare 32-bit
  # decimal (`2130706433`), hex and octal parts (`0x7f000001`, `0177.1`), the short dotted
  # forms (`127.1`) and an IPv4-mapped IPv6 literal in any IPv6 spelling (`::ffff:127.0.0.1`,
  # `::ffff:7f00:1`, `0:0:0:0:0:ffff:7f00:0001`). Compared as text, every one of them walked past
  # an exclude written for `127.0.0.1`.
  #
  # String-local and DNS-free, like `Proxy::Upstream`'s self-loop guard, whose `inet_aton` reader
  # this is. STRICT: a hostname (`example.com`, `12345.com`) is never read as an address.
  module IpFold
    # `host` (bare: no brackets, no root dot) as a dotted-quad IPv4 when it spells one in any of
    # the forms above, else `host` itself. The common hostname returns on the first byte that
    # cannot be part of a number, so the hot path pays a short scan and nothing else.
    def self.fold(host : String) : String
      return host if host.empty?
      if host.includes?(':')
        return mapped_v4(host) || canonical_v6(host) || host
      end
      return host unless numeric_candidate?(host)
      v = inet_aton_u32?(host, octal_quad: OCTAL_QUAD) || return host
      dotted = dotted_quad(v)
      dotted == host ? host : dotted
    end

    # The two expanded spellings of an IPv6 `host` (eight groups, bare and zero-padded), for a
    # glob written against one of them: a glob is not an address, so it cannot be folded to the
    # canonical text the host now has. Empty for anything else.
    def self.expanded_v6(host : String) : Array(String)
      addr, pct, zone = host.partition('%')
      f = Socket::IPAddress.parse_v6_fields?(addr) || return [] of String
      [f.join(':', &.to_s(16)), f.join(':', &.to_s(16).rjust(4, '0'))].map { |s| "#{s}#{pct}#{zone}" }
    end

    # Does the platform resolver read a leading zero in a FOUR-part dotted quad as octal? Linux
    # does (`0177.0.0.1` is 127.0.0.1); Darwin and Windows read those fields as decimal
    # (177.0.0.1). Every shorter form reads a leading zero as octal everywhere. The same split as
    # `Settings`' environment NO_PROXY matcher, so the two agree on the address a dial reaches.
    OCTAL_QUAD = {% if flag?(:linux) %}true{% else %}false{% end %}

    # `h` read as `inet_aton` reads it, folded to a u32 — or nil when it is not that grammar.
    # `octal_quad: false` reads leading-zero fields of a four-part quad as decimal (`OCTAL_QUAD`).
    def self.inet_aton_u32?(h : String, *, octal_quad : Bool = true) : UInt32?
      return nil if h.empty?
      parts = h.split('.')
      return nil if parts.size > 4
      vals = [] of UInt32
      parts.each do |p|
        v = part_value(p, parts.size < 4 || octal_quad) || return nil
        vals << v
      end
      last = vals[-1]
      lead = vals[0...(vals.size - 1)]
      return nil if lead.any? { |v| v > 0xff }
      # inet_aton: with n parts, the last one fills the low `4 - (n - 1)` bytes.
      return nil if last.to_u64 > (1_u64 << (8 * (4 - lead.size))) - 1
      acc = 0_u32
      lead.each_with_index { |v, i| acc |= v << (8 * (3 - i)) }
      acc | last
    end

    # One dotted part: hex after `0x`, octal after a leading zero when `octal` allows, else decimal.
    private def self.part_value(p : String, octal : Bool) : UInt32?
      return nil if p.empty?
      if p.starts_with?("0x") || p.starts_with?("0X")
        p[2..]?.presence.try(&.to_u32?(16))
      elsif p.size > 1 && p.starts_with?('0') && octal
        p[1..].to_u32?(8)
      else
        p.to_u32?(10)
      end
    end

    # Only digits, dots and the letters a hex part can hold (`x` and `a`–`f`): anything else is a
    # hostname, decided without allocating.
    private def self.numeric_candidate?(h : String) : Bool
      h.each_byte do |b|
        next if 0x30_u8 <= b <= 0x39_u8 || b == 0x2e_u8
        next if b == 0x78_u8 || b == 0x58_u8 # x X
        next if 0x61_u8 <= b <= 0x66_u8 || 0x41_u8 <= b <= 0x46_u8
        return false
      end
      true
    end

    # The IPv4 inside an IPv4-mapped IPv6 literal (`::ffff:a.b.c.d` in any IPv6 spelling), or nil.
    private def self.mapped_v4(h : String) : String?
      f = Socket::IPAddress.parse_v6_fields?(h) || return nil
      return nil unless f[0] == 0 && f[1] == 0 && f[2] == 0 && f[3] == 0 && f[4] == 0 && f[5] == 0xffff
      dotted_quad((f[6].to_u32 << 16) | f[7].to_u32)
    end

    # An IPv6 literal in the one text RFC 5952 gives its address (`0:0:0:0:0:0:0:1` and `0::0001`
    # are `::1`), or nil when `h` is not one. Compared as text, an exclude written for `::1` did
    # not hold against the other spellings of it. A zone id names a link, so it stays on the end
    # as written: `fe80::1%en0` is not `fe80::1%en1`.
    private def self.canonical_v6(h : String) : String?
      addr, pct, zone = h.partition('%')
      f = Socket::IPAddress.parse_v6_fields?(addr) || return nil
      "#{Socket::IPAddress.v6(f, 0_u16).address}#{pct}#{zone}"
    end

    private def self.dotted_quad(v : UInt32) : String
      "#{v >> 24}.#{(v >> 16) & 0xff}.#{(v >> 8) & 0xff}.#{v & 0xff}"
    end
  end
end
