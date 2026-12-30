require "./rule"
require "./body_leaks"
require "./internal_host_leak"
require "./sent"
require "./site"

module Gori
  module Probe
    module Passive
      # An application that sends its server an address or a path from inside: `src=http://media.internal/a.png`,
      # `file=/var/www/storage/7.pdf`, `path=s3://acme-prod/reports/`. The server fetches or opens what it is
      # told, so another value there is the first thing to try for SSRF or a path traversal. Low, since the
      # rule sees the value and not what is done with it.
      #
      # The application's own requests only (`Context#app`): the same value in a request of the tester's says
      # nothing. A tool behind the proxy looks like the application, so the addresses that such tools and
      # testers send as a rule are left out by their look: loopback, cloud metadata, `/etc/passwd`, `../`.
      class InternalAddressInParam < Rule
        def info : RuleInfo
          RuleInfo.new("internal_address_in_param", "Internal address or server path in request parameter",
            "Flags an internal host, a path on the server or a storage bucket URI in a parameter the application sends.",
            Category::INFOLEAK)
        end

        # Each way opens with a character that a request has few of.
        class_getter gate : Regex { Utf8.tolerant(/(?<=:)\\?\/\\?\/|%3[aA]%2[fF]%2[fF]|(?:\/|%2[fF])(?:var|usr|srv|opt|mnt|tmp|etc|efs|home|app|inetpub|www|data|root)(?:\\?\/|%2[fF])|(?<=[A-Za-z]:)\\\\|(?:["=]|%22)[C-Zc-z](?::|%3[aA])(?:\\?\/|%2[fF])(?!\/|%2[fF])|%3[aA]%5[cC]|\\\\\\\\[\w.]|%5[cC]%5[cC][\w.]|\.(?:local|internal|intranet|lan|corp|svc|consul)\b|(?<=["=:])(?:10|172|192\.168)\.\d/) }

        class_getter url : Regex { /\A(?:jdbc:)?([a-z][a-z0-9+.\-]{1,20}):\/\/(?:[^\/?#\s]{0,256}@)?(\[[0-9a-f:.]{2,45}\]|[^\/?#:\s\\@,\[\]]{1,253})(:\d{1,5})?(?![^\/?#,;\s])/i }
        # A name without a dot is a host with one of these, and an application's own scheme with any other.
        NETWORKED = Set{"http", "https", "ws", "wss", "grpc", "grpcs", "tcp", "redis", "rediss", "mongodb", "postgres", "postgresql",
                        "mysql", "mariadb", "sqlserver", "oracle", "amqp", "amqps", "kafka", "nats", "ldap", "ldaps", "smb", "nfs", "ftp", "sftp", "rtsp", "rtmp"}
        class_getter bare_host : Regex { /\A(?!(?:localhost|undefined|null|none|example|host|hostname|domain|test|www|server|yourdomain)\z)[a-z][a-z0-9]{0,30}(?:[_\-][a-z0-9]{1,30}){0,5}\z/i }
        class_getter zone : Regex { /\.(?:svc|consul|cluster|private|intra|docker)\z|\.(?:internal|corp|intranet)(?:\.[a-z0-9\-]{1,63}){2,4}\z/i }
        class_getter bucket : Regex { /\A(?:s3[an]?|gs|wasbs?|abfss?|hdfs|oss|cos|r2):\/\/[\w.\-@]{3,}(?:\/|\z)/i }

        # `/app/…` is a route of the site as often: a file of its pages there is no file on the server.
        class_getter unix : Regex { /\A(?:file:\/\/)?\/(?:(?:var\/(?:www|lib|log|data|opt|apps?|tmp|run|spool|task|uploads?)|usr\/(?:share\/(?:nginx|httpd)|local(?!\/(?:bin|lib)\/)|src)|etc(?!\/(?:tags|designs)\/)|tmp|efs|inetpub|www\/wwwroot|data\/www)\/[\w.\-@%+ ~]|(?:srv|opt(?!\/(?:homebrew|in|out)\/)|mnt(?!\/(?:[a-z]|sdcard|media_rw|user)\/)|root)\/[\w.\-]+\/[\w.\-]|home\/(?:[\w.\-]+\/(?:www|public_html|htdocs|apps?|site|current|releases)|(?:ubuntu|ec2-user|centos|debian|forge|ploi|deploy|azureuser|bitnami)|site\/wwwroot)\/|app\/(?!(?:assets|static|public|locales|fonts|img|images)\/)(?:[\w.\-]+\/)+[\w.\-]+\.(?!(?:do|action|jspx?|aspx?|html?|m?js|css|png|jpe?g|svg|gif|webp|avif|ico|woff2?)\z)[a-z]\w{1,4}\z)/ }
        class_getter windows : Regex { /\A(?:file:\/\/\/)?(?:[c-z]:[\\\/](?!fakepath|users[\\\/]|program ?files|programdata|windows[\\\/])[\w.\- ]+[\\\/]|\\\\(?!localhost|127\.)[\w.\-]{2,}\\[\w.\-$]+)/i }

        # What nobody's application sends: the staples of a wordlist.
        class_getter staple : Regex { /\.\.(?:[\\\/]|%(?:25)?(?:2f|5c))|%00|\x00|metadata\.google\.internal|\/etc\/(?:passwd|shadow|hosts|group|issue|hostname)|\/proc\/|win\.ini|boot\.ini|web\.config|[<>|`]|\$\(/i }
        class_getter gateway : Regex { /\A(?:10|172|192)\.\d+\.[01]\.1\z/ }

        # The address of the page that asks, of the one before it, or of the one the browser goes to next.
        class_getter page : Regex { /\A(?:href|(?:page|current|document|window)?(?:location|href)|(?:page|current|document)ur[li]|page|origin|referr?er|ref|parentur[li]|(?:postlogout)?redirect(?:to|ur[li]s?)?|return(?:to|ur[li])|continue|next)\z/ }

        # A sign-on page sends its visitor on to what these name.
        class_getter signon : Regex { /\/(?:cas|adfs|saml2?|sso|idp|openam|siteminderagent|oauth2?|login|logout|signin|signout|wsfed)(?:[\/.]|\z)/i }
        class_getter machine_name : Regex { /\A(?:os|platform)(?:name)?\z/ }
        class_getter machine : Regex { /\A(?:darwin|mac ?os|win(?:32|64|dows)?|linux)\b/i }

        # A parameter for a host alone (`host=10.0.3.4`), and not for a machine in the visitor's own network.
        class_getter host_name : Regex { /\A(?!device|local|printer|camera|client)(?:[a-z]*(?:host|server|backend|upstream|endpoint|node|proxy)(?:name|ip|addr(?:ess)?)?|target)\z/ }
        class_getter address : Regex { /\A([a-z0-9][a-z0-9.\-]{2,252})(?::\d{2,5})?\z/i }

        MAX_REPORTED = 3

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (app = ctx.app) && Sent.taken?(app) && (text = app.input_text)
          return if !InternalAddressInParam.gate.matches?(text) || Sent.report?(app)
          found = found(app)
          return if found.empty?
          acc << Detection.new("internal_address_in_param", Category::INFOLEAK, ctx.host, ctx.url,
            "Application sends an internal address or path", Store::Severity::Low, found.uniq!.join(", "), ctx.fid)
        end

        private def found(app : Context) : Array(String)
          own, inside = Utf8.subject(app.host), inside?(app) || InternalAddressInParam.signon.matches?(Sent.path(app))
          # A program tells of the machine it runs on.
          return [] of String if app.inputs.any? { |input| InternalAddressInParam.machine.matches?(input.value) && InternalAddressInParam.machine_name.matches?(Sent.bare(input.name)) }
          labels = [] of String
          app.inputs.each do |input|
            break if labels.size >= MAX_REPORTED
            next if input.value.bytesize < 6 || InternalAddressInParam.staple.matches?(input.value)
            next unless shown = path(input.value) || (inside ? nil : address(input, own))
            labels << evidence_text("#{input.name} (#{input.where}): #{shown}", 120)
          end
          labels
        end

        # The target is an internal one, or the page is: all of its addresses are.
        private def inside?(app : Context) : Bool
          headers = app.req.headers
          own = Utf8.subject(app.host)
          # A page on `localhost` is a phone app's (Capacitor) or a developer's, and asks a server elsewhere.
          local?(own) || {own, Site.host(headers.get?("Origin")), Site.host(headers.get?("Referer"))}.any? { |host| host && !local?(host) && internal?(host, true) }
        end

        private def path(value : String) : String?
          return value.partition('?')[0] if InternalAddressInParam.bucket.matches?(value)
          value if value.bytesize <= 1024 && (InternalAddressInParam.unix.matches?(value) || InternalAddressInParam.windows.matches?(value))
        end

        private def address(input : Context::Input, own : String) : String?
          name = Sent.bare(input.name)
          return if InternalAddressInParam.page.matches?(name)
          if m = InternalAddressInParam.url.match(input.value)
            Sent.shown(input.value.lchop("jdbc:")) if inside?(m, own)
          elsif InternalAddressInParam.host_name.matches?(name) && (m = InternalAddressInParam.address.match(input.value))
            # `Anns-MacBook-Pro.local`
            return if name == "hostname" && m[1].downcase.ends_with?(".local")
            input.value if internal?(m[1], false) && Site.of(m[1]) != Site.of(own)
          end
        end

        private def inside?(m : Regex::MatchData, own : String) : Bool
          scheme, host = m[1].downcase, m[2].lchop('[').rchop(']')
          # Expo's own, to a phone. A database's address with an `@` in its path has a password with a `/`,
          # and what looks like the host is the user.
          return false if scheme.in?("exp", "exps") || (!scheme.starts_with?("http") && m.post_match.partition('?')[0].includes?('@'))
          # Inside, a name without a dot has no certificate as a rule: `https://acme-ads` is a slip.
          bare = NETWORKED.includes?(scheme) && (scheme != "https" || !m[3]?.nil?)
          internal?(host, bare) && Site.of(host) != Site.of(own)
        end

        private def internal?(host : String, bare : Bool) : Bool
          return false if InternalAddressInParam.gateway.matches?(host)
          return true if whole?(BodyLeaks.private_ip, host) || whole?(InternalHostLeak.internal_host, host) || whole?(InternalHostLeak.ec2_host, host)
          InternalAddressInParam.zone.matches?(host) || (bare && InternalAddressInParam.bare_host.matches?(host))
        end

        private def whole?(pattern : Regex, host : String) : Bool
          pattern.match(host).try { |m| m[0].size == host.size } || false
        end

        private def local?(host : String) : Bool
          host == "localhost" || host.ends_with?(".localhost") || host.starts_with?("127.") || host == "::1"
        end
      end
    end
  end
end
