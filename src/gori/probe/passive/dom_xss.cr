require "./rule"
require "./cspt"
require "./js_scan"

module Gori
  module Probe
    module Passive
      # DOM-based XSS suspicion (category "client"). For each inline/loaded script (already
      # stripped of comments and string literals by JsScan, so noise inside strings/comments is
      # gone) it correlates a DOM taint SOURCE (location.hash, document.URL, postMessage data, …)
      # with an HTML/JS execution SINK (innerHTML, document.write, eval, …) that occur in the
      # SAME statement, the source as it is or in a variable that a statement before gave it to
      # (js_names.cr). This is a heuristic — not sound taint tracking — so it deliberately does
      # NOT flag a bare sink, and it follows no variable that the script checks on the way.
      #
      # `e.data` counts only in a script that listens for messages (Cspt's gate): without a
      # listener it is an AJAX response or an event payload. A source wrapped in
      # `encodeURIComponent(…)` is Low in an HTML sink: only `'` survives the encoding, which breaks
      # out of a JS string in an inline handler and of nothing else. So is one the attacker cannot set
      # from outside (a cookie, web storage, `history.state`): it takes a second bug to fill it.
      class DomXss < Rule
        def info : RuleInfo
          RuleInfo.new("dom_xss", "DOM-based XSS (suspected)",
            "Flags a DOM taint source (location.hash, document.URL, postMessage data, …) flowing into an execution sink (innerHTML, document.write, eval, …) of a page/bundle script, in one statement or through a variable it is kept in.",
            Category::CLIENT)
        end

        # What only the page itself, or somebody already on its site, has written. A link sets none of it.
        OWN_STORES = {"document.cookie", "web storage", "history.state"}
        # Those, and a value that the page only seems to have from the request.
        UNSURE = OWN_STORES.to_a << JsScan::ASKED

        def check(ctx : Context, acc : Array(Detection)) : Nil
          scripts = ctx.client_code
          return if scripts.empty?
          seen = Set(String).new
          budget = PostMessage::Budget.new
          scripts.each_with_index do |code, i|
            kept = ctx.client_scripts_nocomment[i]
            trusted = -> { PostMessage.trusted_spans(kept, code, budget, ctx.sieve) }
            JsScan.source_sink_pairs(code, ctx.answered_taint_index(i), kept, trusted, ctx.sieve).each do |(src, sink)|
              # One detection per distinct source->sink shape on the host (grouping is by
              # (code, host); the pair only needs to surface once).
              next unless seen.add?("#{src} #{sink}")
              acc << Detection.new("dom_xss", Category::CLIENT, ctx.host, ctx.url,
                "Possible DOM-based XSS (#{sink} sink)",
                src.ends_with?(JsScan::ENCODED) || UNSURE.includes?(src) ? Store::Severity::Low : Store::Severity::Medium,
                "#{src} → #{sink}", ctx.fid)
            end
          end
        end
      end
    end
  end
end
