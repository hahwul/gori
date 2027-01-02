require "./rule"

module Gori
  module Probe
    module Passive
      # An auto-generated directory index (category "infoleak"): the server, with no index file
      # to serve, listed the directory instead. That hands over a free file enumeration — backups
      # (`db.sql.gz`, `.env.bak`), editor leftovers, old releases, upload directories — the exact
      # inventory a tester would otherwise have to brute-force for.
      #
      # Anchored on the autoindex TITLE (`<title>Index of /…</title>`, which both Apache's
      # mod_autoindex and nginx's autoindex emit) AND a second structural marker from the same
      # page: the matching `<h1>`, Apache's "Parent Directory" link, or nginx's `<a href="../">`.
      # Requiring two markers keeps a page that merely SAYS "index of" in prose (a docs page, a
      # blog post, a search UI) out — the title alone was the only real FP risk here.
      class DirectoryListing < Rule
        def info : RuleInfo
          RuleInfo.new("directory_listing", "Directory listing",
            "Detects a web server's auto-generated directory index, which enumerates files for anyone who asks.",
            Category::INFOLEAK)
        end

        # Prefilter: both markers below require this literal, and an ordinary HTML page never
        # carries it, so the structural regex passes are skipped for essentially all traffic.
        # Case-sensitive on purpose — both servers emit exactly this casing.
        #
        # A REGEX, not a `String` tested with `includes?` — the point is scan SPEED, not
        # allocation. This gate runs on the body of every 2xx HTML response, and
        # `String#includes?` is a naive byte search where PCRE2 memchrs a plain literal
        # (~79µs vs ~19µs over a 64 KiB page). Same fix as the `includes?` prefilters removed
        # from `debug_mode_exposed` / `sourcemap` / `serialized_object` / `exposed_config`.
        # (`AsciiBytes` remains the right tool only for a SHORT or possibly-invalid-UTF-8
        # subject, where PCRE2 would raise; a scrubbed body text is neither.)
        class_getter needle : Regex { Utf8.tolerant(/Index of \//) }

        class_getter title : Regex { Utf8.tolerant(/<title>\s*Index of \/[^<]*<\/title>/i) }
        # Second marker, any one of: the autoindex heading, Apache's parent link text, or the
        # `../` anchor nginx opens its <pre> block with.
        class_getter structure : Array(Regex) do
          [
            /<h[12][^>]*>\s*Index of (?:<a href="\/">)?\//i, # ASP.NET Core links each part of the path
            /Parent Directory/i,
            /<a href="\.\.\/?">/i,
          ].map { |pattern| Utf8.tolerant(pattern) }
        end

        # The other servers' index pages, each with the same two markers: a literal of the page, which
        # is also the prefilter, and what must stand beside it. Python's `http.server` and Tomcat share
        # a title, IIS names the parent directory in a way of its own and has none to name at the root,
        # then Jetty, Vercel's `serve` and Express's serve-index. Caddy has no marker a page could not hold by chance.
        class_getter others : Array({Regex, Regex, Regex}) do
          [
            {/irectory [Ll]isting [Ff]or \[?\//, /<title>\s*Directory listing for \[?\/[^<]*<\/title>/i, /<h1>\s*Directory listing for \[?\//i},
            {/\[To Parent Directory\]/, /<title>[^<]* - \/[^<]*<\/title>/i, /\[To Parent Directory\]<\/A>/i},
            {/ - \/<\/title>/, /<title>[^<]{1,255} - \/<\/title>/, /<H1>[^<]{1,255} - \/<\/H1><hr>/},
            # IIS below the root, whose link to the parent directory is written in the language of the server.
            {/<\/H1><hr>/, /<title>[^<]{1,255} - \/[^<]{1,1000}<\/title>/, /<H1>[^<]{1,255} - \/[^<]{1,1000}<\/H1><hr>\s*+<pre>\s*+<A HREF="/},
            {/Directory: \//, /<title>\s*Directory: \/[^<]*<\/title>/i, /<h1[^>]*>\s*Directory: \//i},
            {/<title>Files within /, /<title>Files within [^<]{1,255}<\/title>/, /<ul id="files"/},
            {/listing directory \//, /<title>\s*listing directory \/[^<]*<\/title>/i, /<ul id="files"/i},
          ].map { |(needle, title, beside)| {Utf8.tolerant(needle), Utf8.tolerant(title), Utf8.tolerant(beside)} }
        end

        # Go's `http.FileServer` writes no title: its whole answer is a `<pre>` of links, one a line,
        # behind the two lines newer versions open with.
        class_getter go_index : Regex do
          Utf8.tolerant(/\A(?:<!doctype html>\n<meta name="viewport" content="width=device-width">\n)?<pre>\n<a href="[^"\n]*">[^<\n]*<\/a>\n(?:<a href="|<\/pre>\n?\z)/)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          return unless ctx.html?
          # Only a served listing counts; a 403/404 error page can carry the same words.
          return unless (200..299).includes?(resp.status)
          text = ctx.body_text
          return if text.nil? || !DirectoryListing.index?(text, ctx.sieve)
          acc << Detection.new("directory_listing", Category::INFOLEAK, ctx.host, ctx.url,
            "Directory listing enabled (auto-generated index)", Store::Severity::Low,
            "autoindex page", ctx.fid)
        end

        # Whether an HTML page is a server's own index of a directory. Shared with `directory_listing_active`,
        # which has no `sieve` of the text.
        def self.index?(text : String, sieve : TextSieve::Sieve? = nil) : Bool
          autoindex?(text, sieve) || other_index?(text, sieve) || go_index.matches?(text)
        end

        private def self.autoindex?(text : String, sieve : TextSieve::Sieve?) : Bool
          !JsScan.absent?(sieve, needle) && needle.matches?(text) && title.matches?(text) && structure.any?(&.matches?(text))
        end

        private def self.other_index?(text : String, sieve : TextSieve::Sieve?) : Bool
          others.any? do |(needle, title, beside)|
            !JsScan.absent?(sieve, needle) && needle.matches?(text) && title.matches?(text) && beside.matches?(text)
          end
        end
      end
    end
  end
end
