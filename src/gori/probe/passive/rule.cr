require "../issue"
require "./context"
require "../../utf8"

module Gori
  module Probe
    module Passive
      # A passive rule: pure, zero-request analysis of one captured flow. Each rule appends its
      # Detections to `acc`. Rules self-gate (e.g. `return unless resp = ctx.response`), so the
      # orchestrator just runs every registered rule in order. One rule per file under
      # `passive/`; register new ones in `Passive::RULES` (passive.cr).
      abstract class Rule
        abstract def check(ctx : Context, acc : Array(Detection)) : Nil

        # Static identity for the Rules sub-tab (list + per-rule enable/disable). One RuleInfo
        # per class; the analyzer skips a rule when its `info.id` is in the project disabled set.
        abstract def info : RuleInfo

        # Does it read what `Repeats` leaves out when it tells whether an exchange was scanned before: a header
        # of `Repeats::VOLATILE`? Then it is run for a repeated one too, so it must not read a body.
        def each_time? : Bool
          false
        end

        # Target-chosen text bound for stored evidence: controls and bidi overrides dropped,
        # every comma dropped because `Store.merge_evidence` splits on ", ", and capped. Non-ASCII
        # letters are kept, since a disclosed name can legitimately carry them.
        protected def evidence_text(s : String, max : Int32 = 64) : String
          cleaned = s.scrub.gsub(/[\p{Cc}\x{200E}\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}]/, "").gsub(/,\s*/, " ").strip
          cleaned.size > max ? cleaned[0, max] : cleaned
        end
      end
    end
  end
end
