require "./rule"

module Gori
  module Probe
    module Passive
      # A web framework's DEBUG mode / interactive debugger / profiler reachable in production
      # (category "infoleak"). This is deliberately DISTINCT from the sibling `error_stack_leak`,
      # which flags any stack trace in a body: here the signal is a framework's own debug UI —
      # Symfony's profiler, Werkzeug's / Rails' interactive console, Laravel's Whoops/Ignition,
      # the Django technical-error page, ASP.NET detailed errors. Two things follow that a generic
      # trace does not carry: the remediation is specific and singular ("turn debug off"), and
      # some of these pages are live REMOTE-CODE-EXECUTION consoles, not merely disclosure — so
      # they earn High while a profiler/error page is Medium.
      #
      # PRECISION over recall: every marker is a string the debug UI emits about ITSELF (a
      # console title, a profiler header, a framework version banner that only the debug page
      # renders), never a word a page ABOUT the framework would carry. Body markers are gated to
      # HTML responses; the header marker is content-type-agnostic (it rides every response while
      # the profiler is on).
      class DebugModeExposed < Rule
        def info : RuleInfo
          RuleInfo.new("debug_mode_exposed", "Debug mode exposed",
            "Detects framework debug mode, interactive debuggers, and profilers reachable in " \
            "production (Symfony, Werkzeug/Flask, Django, Starlette, Laravel, Rails, ASP.NET, IIS), and " \
            "a Vite or Next.js development server.",
            Category::INFOLEAK)
        end

        # {cheap prefilters, confirming pattern, evidence label, severity}. With prefilters, one of
        # them must match before the pattern is tried.
        #
        # The prefilters here used to be `String` needles tested with `String#includes?`, and on
        # this rule that was a straight PESSIMISATION: `String#includes?` is a naive byte search,
        # while PCRE2 skips a non-matching subject with its own start optimization. Over a 64 KiB
        # HTML body one `includes?` cost ~85µs and the pattern it guarded cost ~19µs, so every
        # HTML flow paid ~600µs to save nothing — the rule was the second most expensive on a
        # large document. Same finding, same file-level shape, as the `includes?`-before-regex
        # guards removed elsewhere in this tree: never hand-roll a prefilter in front of
        # something that already prefilters itself, and settle it by measurement.
        #
        # So the list is empty for every pattern PCRE already anchors on a literal, and holds cheap
        # LITERAL REGEXES (not `includes?`) only where the confirming pattern cannot anchor itself:
        # the Rails web-console alternation, which opens on `<[^>]+`, and Ignition's three markers,
        # which share no byte to skip on (16.4µs over an 18 KB page as one alternation, 1.5µs as
        # the two literals every one of them holds).
        class_getter signatures : Array({Array(Regex), Regex, String, Store::Severity}) do
          ([
            # Werkzeug/Flask interactive debugger — a live Python console (RCE if the PIN is off or
            # brute-forced). The page's own <title> suffix, `// Werkzeug Debugger</title>`: the bare
            # name is also what documentation calls it.
            {[] of Regex,
             /\/\/ Werkzeug Debugger<\/title>/,
             "Werkzeug interactive debugger", Store::Severity::High},
            # Rails web-console — an in-browser IRB on the error page (RCE). The gem renders
            # `<div id="console" data-mount-point='/__web_console' data-session-id='…'>`, so the id
            # and the mount point are required on ONE tag: an id that merely starts with `console-`
            # is any page's own tab or log panel. The gate holds a necessary substring of BOTH
            # alternatives.
            #
            # Case-INSENSITIVE, and that is load-bearing: the pattern it guards is /i, so a
            # case-sensitive gate would drop `DATA-CONSOLE-SESSION` / `<DIV ID="CONSOLE" DATA-…>`
            # — uppercased markup out of a template, a minifier or a proxy — and silently lose a
            # HIGH (RCE) finding. That is exactly the bug `reverse_tabnabbing` shipped once: an /i
            # regex paired with a case-SENSITIVE membership test. `/i` on a literal costs the same
            # as a case-sensitive one (see the measurements in body_leaks), so there is nothing to
            # trade here.
            #
            # `[^<>]`, not `[^>]`: a body of unclosed tags made each of them read to the end.
            {[/data-(?:mount-point|console-session)/i],
             /<\w++(?=[^<>]*\bid\s*=\s*["']console["'])(?=[^<>]*\bdata-mount-point\s*=)|data-console-session/i,
             "Rails web-console", Store::Severity::High},
            # Django DEBUG=True technical error page, by the row of its request table. The bare
            # `Django Version:` is also in every traceback pasted into a forum post or a bug report.
            # The debug 404 has no such row; its footer names the setting, in markup of its own.
            {[] of Regex,
             /<th[^>]*>\s*Django Version:|<code>DEBUG = True<\/code> in\s+your Django settings\s+file\.\s+Change\s+that\s+to/,
             "Django debug page (DEBUG=True)", Store::Severity::Medium},
            # Starlette and FastAPI with `debug=True`, by the page's own title.
            {[] of Regex,
             /<title>Starlette Debugger<\/title>/,
             "Starlette debug page", Store::Severity::Medium},
            # `Rack::ShowExceptions`, and Sinatra's copy of it, by the footer that names the setting.
            {[] of Regex,
             /seeing this error because you\s+(?:use\s+<code>Rack::ShowExceptions<\/code>|have\s+enabled\s+the\s+<code>show_exceptions<\/code>)/,
             "Rack/Sinatra debug page (show_exceptions)", Store::Severity::Medium},
            # Symfony's exception page, which a production install with `APP_DEBUG=1` has without the
            # profiler and its header.
            {[] of Regex,
             /<div class="(?:exception-summary[ "]|trace trace-as-html")/,
             "Symfony exception page (APP_DEBUG)", Store::Severity::Medium},
            # Laravel Ignition (the modern debug page). Its client bundle / config marker.
            {[/ignition/i, /flare-client/i],
             /laravel-ignition|"ignitionConfig"|flare-client/i,
             "Laravel Ignition debug page", Store::Severity::Medium},
            # Whoops (older Laravel / generic PHP). The namespaced handler class is printed in the
            # page frames — a prose "whoops" cannot produce `Whoops\Something`.
            {[] of Regex,
             /Whoops\\[A-Z]\w+/,
             "PHP Whoops error page", Store::Severity::Medium},
            # Rails development exception page (`config.consider_all_requests_local = true`). The
            # source-extract heading is dev-only; the production page says "something went wrong".
            # The line number is in a tag of its own there, which a quoted heading does not keep.
            {[] of Regex,
             /Extracted source \(around lines? <\w+>#/,
             "Rails development error page", Store::Severity::Medium},
            # The development page for a missing route or template has no source extract, but it
            # prints the application's directory under its message.
            {[] of Regex,
             /<code>Rails\.root: \//,
             "Rails development error page", Store::Severity::Medium},
            # ASP.NET Core's developer exception page, by its heading.
            {[] of Regex,
             /<h1>An unhandled exception occurred while processing the request\.<\/h1>/,
             "ASP.NET Core developer exception page", Store::Severity::Medium},
            # IIS with its detailed errors on for everyone: the module, the handler and the physical path. Its
            # title is in the language of the server (`IIS 10.0 자세한 오류 - 404.0 - Not Found`).
            {[] of Regex,
             /<title>(?=[^<]{0,40}\bIIS \d{1,2}\.\d)[^<]{4,80} - \d{3}\.\d{1,2} - /,
             "IIS detailed error page", Store::Severity::Medium},
            # A development server in front of visitors: it serves the sources as they are.
            {[] of Regex,
             /<script\b[^<>]{0,200}\bsrc=["']?[^"'<>\s]{0,200}\/@vite\/client\b/,
             "Vite development server", Store::Severity::Medium},
            # The App Router escapes its data into a script, and calls it `b` since Next.js 15, at the root
            # of it or behind another of its short names.
            {[/development/] of Regex,
             /"buildId":"development"|\\"buildId\\":\\"development\\"|(?:(?:\b|\\n)0:\{(?:\\"c\\":\\"[^"\\]{0,100}\\",)?|\\"(?:[PS]\\":(?:null|true|false)|d\\":\\"\$[^"\\]{0,100}\\"),)\\"b\\":\\"development\\"|\b(?:src|href)=["'][^"'<>\s]{0,200}\/_next\/static\/development\//,
             "Next.js development server", Store::Severity::Medium},
          ] of {Array(Regex), Regex, String, Store::Severity}).map do |(prefilters, pattern, label, severity)|
            {prefilters.map { |p| Utf8.tolerant(p) }, Utf8.tolerant(pattern), label, severity}
          end
        end

        # Names of a package or a class, which an upgrade guide or an answer prints too. The page
        # itself is always an error.
        ERROR_ONLY = Set{"Laravel Ignition debug page", "PHP Whoops error page", "IIS detailed error page"}

        # The toolbars a framework adds to every page: queries, session, configuration, each by the
        # element or the asset it puts there itself. They stand just before `</body>`, so they are
        # looked for in the larger prefix.
        class_getter toolbars : Array({Array(Regex), Regex, String, Store::Severity}) do
          ([
            {[/debugbar/i] of Regex,
             /<script\b[^>]{0,200}>[^<]{0,300}?new PhpDebugBar\.DebugBar\(|(?:src|href)\s*=\s*["'][^"'<>\s]{0,200}\/_debugbar\/assets\//,
             "Laravel Debugbar", Store::Severity::Medium},
            {[] of Regex,
             /<div id="djDebug"/,
             "Django Debug Toolbar", Store::Severity::Medium},
            {[] of Regex,
             /<div id="yii-debug-toolbar"/,
             "Yii debug toolbar", Store::Severity::Medium},
            {[/debugbar_loader/] of Regex,
             /<script\b[^<>]{0,200}\bid="debugbar_loader"/,
             "CodeIgniter debug toolbar", Store::Severity::Medium},
            {[/__debug_kit/] of Regex,
             /<script\b[^<>]{0,200}\bid="__debug_kit(?:_script)?"/,
             "CakePHP DebugKit", Store::Severity::Medium},
            {[] of Regex,
             /<div id="flDebug"/,
             "Flask debug toolbar", Store::Severity::Medium},
          ] of {Array(Regex), Regex, String, Store::Severity}).map do |(prefilters, pattern, label, severity)|
            {prefilters.map { |p| Utf8.tolerant(p) }, Utf8.tolerant(pattern), label, severity}
          end
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response

          check_headers(ctx, acc)

          # Body markers only make sense in a rendered document; an API/JSON body or a script
          # bundle never carries a debug UI, and gating to HTML keeps the scan off large bundles.
          return unless ctx.html?
          text = ctx.body_text
          return if text.nil? || text.empty?

          error = ctx.response.try(&.status.>=(400))
          report(ctx, acc, text, DebugModeExposed.signatures) { |label| error || !ERROR_ONLY.includes?(label) }
          report(ctx, acc, ctx.client_body_text || text, DebugModeExposed.toolbars) { true }
          check_aspnet(ctx, acc, text)
        end

        private def report(ctx : Context, acc : Array(Detection), text : String,
                           table : Array({Array(Regex), Regex, String, Store::Severity}), & : String -> Bool) : Nil
          table.each do |(prefilters, pattern, label, severity)|
            next unless ctx.sieve.may?(pattern) && (prefilters.empty? || prefilters.any?(&.matches?(text)))
            acc << det(ctx, label, severity) if pattern.matches?(text) && yield label
          end
        end

        # Symfony's web profiler stamps X-Debug-Token(-Link) on EVERY response while it is on, so
        # it is a header check independent of status/content-type. The `-Link` variant even hands
        # over the absolute profiler URL. Presence means the profiler toolbar is reachable in this
        # environment — an internal-state disclosure surface (routes, queries, sessions, config).
        #
        # Laravel's Clockwork and Yii's debugger name the record of a request in the same way.
        private def check_headers(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          if resp.headers.get?("X-Debug-Token") || resp.headers.get?("X-Debug-Token-Link")
            acc << det(ctx, "Symfony profiler (X-Debug-Token header)", Store::Severity::Medium)
          end
          acc << det(ctx, "Clockwork (X-Clockwork-Id header)", Store::Severity::Medium) if resp.headers.get?("X-Clockwork-Id")
          if resp.headers.get?("X-Debug-Tag") && resp.headers.get?("X-Debug-Link")
            acc << det(ctx, "Yii debugger (X-Debug-Tag header)", Store::Severity::Medium)
          end
        end

        # ASP.NET detailed error page. The "Server Error in '/' Application" banner ALSO appears on the
        # SAFE remote page (customErrors on), which is the opposite of a finding — that page says the
        # details are hidden. So the detailed page is confirmed by a real detail section (`Stack
        # Trace:`, or the source a parser or compilation error quotes) AND the ABSENCE of the "settings
        # … prevent … viewed remotely" sentence the safe page carries. The banner regex is run directly
        # — its `Server Error in '` literal prefix is what PCRE anchors on, so the `includes?("Server
        # Error in")` that used to guard it only added a naive scan (~85µs) in front of a ~22µs one. The
        # two `includes?` below it stay: they are reached only once the banner has ALREADY matched, i.e.
        # on an actual ASP.NET error page, so they cost nothing on the ordinary responses this rule
        # spends its time on.
        ASPNET_DETAILS = {"Stack Trace:", "Source Error:", "Source File:"}
        class_getter aspnet_detail_heading : Regex { Utf8.tolerant(/<b>\s*(?:Stack Trace|Source Error|Source File):/) }
        class_getter aspnet_banner : Regex { Utf8.tolerant(/Server Error in '[^']*' Application/) }

        private def check_aspnet(ctx : Context, acc : Array(Detection), text : String) : Nil
          return unless ctx.sieve.may?(DebugModeExposed.aspnet_banner) && DebugModeExposed.aspnet_banner.matches?(text)
          return unless ASPNET_DETAILS.any? { |detail| text.includes?(detail) }
          # An answer about the page quotes its words, not its markup, and is no error itself.
          return unless ctx.response.try(&.status.>=(500)) || DebugModeExposed.aspnet_detail_heading.matches?(text)
          return if text.includes?("prevent the details of the application error from being viewed")
          acc << det(ctx, "ASP.NET detailed error page", Store::Severity::Medium)
        end

        # One code for the family (same finding class — "a debug surface is reachable" — acted on
        # together). The framework NAME rides in `evidence`; the title is FIXED so upsert's
        # severity-driven title adoption has nothing to swap when a High and a Medium share a host.
        private def det(ctx : Context, label : String, severity : Store::Severity) : Detection
          Detection.new("debug_mode_exposed", Category::INFOLEAK, ctx.host, ctx.url,
            "Framework debug mode or debugger exposed", severity, label, ctx.fid)
        end
      end
    end
  end
end
