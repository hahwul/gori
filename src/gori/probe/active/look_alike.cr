require "socket"

module Gori
  module Probe
    module Active
      # A host name built to pass every weak allowlist check an attacker can satisfy and fail the
      # sound ones: `<host>.<tag>-<base>`. Put in a URL it starts with `scheme://<host>` (a prefix
      # check), contains the host (a substring check) and ends with the base domain glued to a
      # label (an undotted suffix check). It is not the host itself and does not end in `.<host>`,
      # so an exact or a dotted-suffix allowlist refuses it, and its own base domain is not the
      # target's, so it is never a sibling a legitimate `*.base` allows. For a host longer than its
      # base domain it ends with the base, not the whole host: no name ends with `api.acme.com`
      # without sitting under `acme.com`. An IPv4 literal gets the prefix and substring forms
      # only (`<ip>.<tag>-probe.example`), since no registrable name ends in an address.
      #
      # Not caught: a regular expression with an unescaped dot (`api.acme.com` matching
      # `apixacme.com`), and a check that trusts every subdomain of a host the attacker can take
      # over. Both need a name this cannot guess.
      module LookAlike
        # Second-level labels under a two-letter country code that a registrar sells under
        # (`acme.co.uk`), for `base_domain`.
        SECOND_LEVEL = Set{"co", "com", "net", "org", "gov", "edu", "ac", "ne", "or", "go", "gob", "gouv"}

        # nil for an IPv6 literal, which no name can embed.
        def self.host(host : String, tag : String) : String?
          h = host.downcase.rchop('.') # a fully qualified `api.acme.com.`
          return nil if Socket::IPAddress.valid_v6?(h.lchop('[').rchop(']'))
          return "#{h}.#{tag}-probe.example" if Socket::IPAddress.valid_v4?(h)
          "#{h}.#{tag}-#{base_domain(h)}"
        end

        # ponytail: two or three trailing labels, not the Public Suffix List; a PSL if a target's
        # base domain is ever misread.
        def self.base_domain(host : String) : String
          labels = host.split('.')
          n = labels.size >= 3 && labels[-1].size == 2 && SECOND_LEVEL.includes?(labels[-2]) ? 3 : 2
          labels.last(n).join('.')
        end
      end
    end
  end
end
