require "socket"
require "uri"
require "../../utf8"
require "./context"

module Gori
  module Probe
    module Passive
      # Which site a host belongs to, near enough to tell a page from a service of somebody else's. No
      # public suffix list: a two-letter country keeps three labels behind one of the usual second ones
      # (`co.kr`), and so do the hosts where every customer has a name of their own. A second one that is a
      # word somebody else has registered elsewhere (`web.de`, `ad.nl`) counts with its own countries only.
      module Site
        SHARED = Set{"github.io", "gitlab.io", "vercel.app", "netlify.app", "herokuapp.com", "web.app", "firebaseapp.com",
                     "pages.dev", "workers.dev", "azurewebsites.net", "cloudfront.net", "run.app", "onrender.com", "fly.dev",
                     "myshopify.com", "appspot.com", "ngrok.io", "ngrok-free.app", "supabase.co", "auth0.com", "okta.com"}

        SECOND = Set{"co", "com", "net", "org", "ac", "edu", "gov", "go", "or", "ne", "gob", "gouv", "govt", "mil", "nom", "sch",
                     "ltd", "plc", "gen", "firm"}
        SECOND_IN = Set{"me.uk", "nhs.uk", "police.uk", "me.ke", "me.tz", "info.ke", "id.au", "on.ca", "re.kr", "pe.kr", "hs.kr", "ms.kr", "es.kr", "kg.kr",
                        "lg.jp", "gr.jp", "ed.jp", "ad.jp", "in.th", "in.ua", "in.rs", "ind.in", "ind.br", "web.id", "web.za", "web.tr", "web.ve", "web.pk",
                        "info.tr", "info.ve", "info.pl"}

        def self.of(host : String) : String
          host = host.downcase.rchop('.')
          return host if Socket::IPAddress.valid?(host) || host.starts_with?('[')
          return host if host.ends_with?(".amazonaws.com") # a bucket's or an API's, each its own
          labels = host.split('.')
          return host if labels.size <= 2
          pair = labels.last(2).join('.')
          wide = SHARED.includes?(pair) || SECOND_IN.includes?(pair) || (labels[-1].size == 2 && SECOND.includes?(labels[-2]))
          labels.last(wide ? 3 : 2).join('.')
        end

        # The host of an absolute URL, nil for anything else.
        def self.host(url : String?) : String?
          return unless url && (at = (url = Utf8.subject(url)).index("://"))
          authority = url[at + 3..].partition(/[\/?#\\]/)[0].rpartition('@')[2]
          return authority.partition(']')[0].lchop('[').presence if authority.starts_with?('[')
          authority.partition(':')[0].presence
        end

        # The host of the page that sent this request to another site, nil when it stayed on its own.
        def self.sender(ctx : Context) : String?
          headers = ctx.req.headers
          fetch = headers.get?("Sec-Fetch-Site").try(&.strip)
          return unless fetch.nil? || fetch == "cross-site"
          page = host(headers.get?("Origin")) || host(headers.get?("Referer")) || return
          page unless of(page) == of(ctx.host)
        end
      end
    end
  end
end
