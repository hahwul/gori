require "./rule"

module Gori
  module Probe
    module Passive
      # Subdomain-takeover suspicion (category "infoleak"): a host whose error page is the hosting
      # provider's own "nothing is claimed here" page. That is the dangling-CNAME shape — DNS for
      # `assets.example.com` still points at S3 / GitHub Pages / Heroku, but the bucket, site or app
      # behind it is gone, so anyone who can create a resource with that name inherits the hostname,
      # its TLS-terminated origin, and every cookie scoped to the parent domain.
      #
      # Passive by construction: the evidence is the captured error page, which already proves both
      # halves — the name RESOLVED to this provider (we reached it), and the provider says the
      # backing resource does not exist. What it cannot prove is that the DNS record is a CNAME the
      # operator still controls (rather than, say, a wildcard someone else owns), so the finding is
      # "possible" and confirming it is a DNS lookup away.
      #
      # Two screens keep it quiet, and both are necessary:
      #   * the response must be an ERROR (status >= 400). Every one of these pages is served as a
      #     4xx/5xx by its provider, while a docs page, a status-page write-up or a Stack Overflow
      #     answer QUOTING the same sentence is a 200 — that single gate removes the whole "someone
      #     wrote about it" false-positive class.
      #   * the request host must not be the provider's OWN domain. Browsing `foo.s3.amazonaws.com`
      #     or a bare `*.herokuapp.com` directly and getting "no such bucket/app" means the name is
      #     the provider's to hand out, not a customer subdomain dangling at it — there is nothing
      #     to take over, and without this screen every direct hit on a deleted bucket is a finding.
      class SubdomainTakeover < Rule
        def info : RuleInfo
          RuleInfo.new("subdomain_takeover", "Subdomain takeover (suspected)",
            "Flags an error page in which the hosting provider says the backing resource is unclaimed " \
            "(S3/GCS bucket, GitHub Pages, Heroku, Pantheon, Surge, Shopify, Fastly, Azure, Zendesk, Vercel, Netlify, " \
            "Ghost and others) — " \
            "the dangling-DNS shape an attacker can claim.",
            Category::INFOLEAK)
        end

        # {marker, service label, the provider's own domains, severity}.
        #
        # Each marker is a sentence or an error code the provider emits and nobody else does, so the
        # match itself needs no corroborating structure (contrast `directory_listing`, whose "Index
        # of /" is ordinary prose and needs a second marker). Apostrophes are written as a class so
        # the typographic form a provider's HTML actually ships (’) matches alongside the ASCII one.
        #
        # High is reserved for the five whose page means "this name is unregistered on this
        # platform, create it and it is yours" — the takeover is one signup away. The rest are
        # Medium: the resource is unclaimed, but claiming the HOSTNAME on those platforms takes an
        # account-level step (a verified domain, a paid plan) that this response does not evidence.
        class_getter signatures : Array({Regex, String, Array(String), Store::Severity}) do
          [
            # S3 and GCS both answer a missing bucket with this XML error code. The S3 website
            # endpoint, which a static site's CNAME points at, answers with an HTML list instead.
            # Google's own answer is Medium (`check`): a bucket that is named after a domain takes proof
            # of owning it.
            {/<Code>NoSuchBucket<\/Code>|<li>Code: NoSuchBucket<\/li>/, "unclaimed S3/GCS bucket",
             ["amazonaws.com", "amazonaws.com.cn", "googleapis.com", "r2.cloudflarestorage.com", "digitaloceanspaces.com",
              "backblazeb2.com", "wasabisys.com", "linodeobjects.com", "aliyuncs.com", "myqcloud.com",
              "myhuaweicloud.com", "r2.dev", "scw.cloud", "vultrobjects.com", "oraclecloud.com",
              "yandexcloud.net", "appdomain.cloud"], Store::Severity::High},
            {/There isn[’']t a GitHub Pages site here\./, "unclaimed GitHub Pages site",
             ["github.io", "github.com"], Store::Severity::High},
            # Heroku's 404 for an app that does not exist is served from its CDN error page.
            {/herokucdn\.com\/error-pages\/no-such-app\.html/, "unclaimed Heroku app",
             ["herokuapp.com", "herokudns.com"], Store::Severity::High},
            # The second is what Pantheon answers since it dropped the gods.
            {/The gods are wise, but do not know of the site which you seek|<title>404 - Unknown site<\/title>(*COMMIT)[\s\S]{0,2000}?The page could not be loaded properly/, "unclaimed Pantheon site",
             ["pantheonsite.io"], Store::Severity::High},
            # `surge --domain <name>` publishes to any name that points here.
            {/<h1>project not found<\/h1>(*COMMIT)[\s\S]{0,8000}?href="https:\/\/surge\.sh"/, "unclaimed Surge project",
             ["surge.sh"], Store::Severity::High},
            {/Sorry, this shop is currently unavailable/, "unclaimed Shopify store",
             ["myshopify.com"], Store::Severity::Medium},
            {/Fastly error: unknown domain/, "domain not configured on Fastly",
             ["fastly.net", "fastlylb.net"], Store::Severity::Medium},
            {/404 Web Site not found|Error 404 - Web app not found/, "unclaimed Azure app service",
             ["azurewebsites.net", "cloudapp.net", "trafficmanager.net", "azureedge.net"], Store::Severity::Medium},
            {/Help Center Closed/, "unclaimed Zendesk help centre",
             ["zendesk.com"], Store::Severity::Medium},
            {/DEPLOYMENT_NOT_FOUND/, "unclaimed Vercel deployment",
             ["vercel.app", "vercel.com", "now.sh"], Store::Severity::Medium},
            {/Whatever you were looking for doesn[’']t currently exist at this address/, "unclaimed Tumblr blog",
             ["tumblr.com"], Store::Severity::Medium},
            # `(*COMMIT)` gives a marker of two parts one try: a page that repeats the first part would
            # otherwise be read again from each of them.
            #
            # Each of these is what the service answered in December 2026 to a `Host` it does not know.
            # Netlify's 404 for a page missing from a site it does have is another text.
            {/\ANot Found - Request ID: [0-9A-Z]{26}/, "unclaimed Netlify site",
             ["netlify.app", "netlify.com"], Store::Severity::Medium},
            {/Failed to resolve DNS path for this host/, "unclaimed Ghost site",
             ["ghost.io", "ghost.org"], Store::Severity::Medium},
            {/No settings were found for this company:/, "unclaimed Help Scout docs site",
             ["helpscoutdocs.com", "helpscout.net", "helpscout.com"], Store::Severity::Medium},
            {/There(?:'|’|&#x27;|&#39;)s no Canny workspace at this address/, "unclaimed Canny workspace",
             ["canny.io"], Store::Severity::Medium},
            {/This domain is not configured for link redirection\./, "domain not configured on Short.io",
             ["short.io", "short.cm"], Store::Severity::Medium},
            {/The application you're trying to access doesn't seem to exist\.(*COMMIT)[\s\S]{0,8000}?clever cloud/, "unclaimed Clever Cloud app",
             ["cleverapps.io", "clever-cloud.com"], Store::Severity::Medium},
            {/Sorry, couldn(?:'|’|&rsquo;)t find the status page/, "unclaimed Pingdom status page",
             ["pingdom.com"], Store::Severity::Medium},
            {/The URL you've accessed does not provide a hub\./, "unclaimed Uberflip hub",
             ["uberflip.com"], Store::Severity::Medium},
            {/App not found\s*<\/div>(*COMMIT)[\s\S]{0,1000}?This app may not be published yet[\s\S]{0,8000}?https:\/\/softr\.io/, "unclaimed Softr app",
             ["softr.app", "softr.io"], Store::Severity::Medium},
            {/<title>404 Not Found \| Launchrock<\/title>/, "unclaimed LaunchRock site",
             ["launchrock.com"], Store::Severity::Medium},
            {/https:\/\/cargo\.site\/type\/css(*COMMIT)[\s\S]{0,8000}?<div class="notfound">/, "unclaimed Cargo site",
             ["cargo.site", "cargocollective.com"], Store::Severity::Medium},
            {/This domain isn't connected to any\s+<br>\s*account on the <a href="https:\/\/flexbe\.com/, "domain not configured on Flexbe",
             ["flexbe.com"], Store::Severity::Medium},
          ].map { |(marker, label, suffixes, severity)| {Utf8.tolerant(marker), label, suffixes, severity} }
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          return unless resp.status >= 400
          return unless text = ctx.body_text
          host = ctx.host.downcase
          return if other_name?(ctx, host)
          # One anchored scan each, with no alternation gate in front: the miss is every ordinary 404,
          # and one eleven-way alternation cost three times what ten scans cost (23µs against 7µs
          # over an 18 KB page).
          SubdomainTakeover.signatures.each do |(marker, service, own, sev)|
            next unless marker.matches?(text)
            next if provider_host?(host, own) || bucket_in_path?(ctx, text)
            sev = Store::Severity::Medium if own.includes?("googleapis.com") && resp.headers.get?("X-GUploader-UploadID")
            acc << Detection.new("subdomain_takeover", Category::INFOLEAK, ctx.host, ctx.url,
              "Possible subdomain takeover (#{service})", sev, service, ctx.fid)
            return # one provider per response; a page cannot be two providers' error pages
          end
        end

        # A request sent to this host with another name in `Host:`, as a routing test does, gets the page
        # for that name. An address has no name of its own, and one asked for by address says it there.
        private def other_name?(ctx : Context, host : String) : Bool
          return false if Socket::IPAddress.valid?(host.strip("[]"))
          asked = ctx.req.headers.get?("Host").try(&.strip.downcase) || return false
          name, colon, port = asked.rpartition(':')
          asked = name if !colon.empty? && port.to_i?
          !asked.empty? && asked.strip("[]").rchop('.') != host.strip("[]").rchop('.')
        end

        class_getter bucket_name : Regex { Utf8.tolerant(/<BucketName>([^<]{3,63})<\/BucketName>/) }

        # AWS's `HostId` is base64. MinIO writes lower-case hex there and Ceph the zone's name.
        class_getter aws_host_id : Regex { Utf8.tolerant(/<HostId>(?=[a-z0-9+\/]{0,60}[A-Z])[A-Za-z0-9+\/=]{40,}<\/HostId>/) }

        # The bucket the error names is the one the PATH asked for (`s3.corp.test/backups/…`): a
        # storage server of the target's own (MinIO, Ceph) says so for every name it does not have.
        # A dangling record is the other way round, the host names the bucket. When the answer is
        # AWS's own, a site that proxies a path to S3 is asking for a bucket anyone can create.
        private def bucket_in_path?(ctx : Context, text : String) : Bool
          return false unless m = SubdomainTakeover.bucket_name.match(text)
          return false if ctx.response.try(&.headers.get?("Server")) == "AmazonS3" || SubdomainTakeover.aws_host_id.matches?(text)
          ctx.req.target.partition('?')[0].split('/')[1]? == m[1]
        end

        # The request host IS the provider (or a name under it), so there is no customer record
        # dangling at the provider — we simply asked the provider for something it does not host.
        private def provider_host?(host : String, own : Array(String)) : Bool
          own.any? { |d| host == d || host.ends_with?(".#{d}") }
        end
      end
    end
  end
end
