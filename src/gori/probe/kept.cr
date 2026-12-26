require "../store"
require "./issue"

module Gori
  module Probe
    module Scan
      # A scan's detections for `Persist`, without those that would change nothing in their row but
      # its count. The flows of a project repeat the same dozen findings, and holding every one of
      # them until the end took 1 GB on 100,000 flows.
      #
      # What is held must settle a row exactly as the whole list would, whatever the row holds
      # already (`Store#upsert_probe_issues`): the first PROBE_AFFECTED_CAP URLs, every evidence that
      # adds something, every proof worth filing, and every rise in severity.
      class Kept
        private class Row
          getter urls = Set(String).new
          # The most severe detection of each origin, because the store asks for the origin before it
          # raises a finding that a confirm check settled.
          getter best = {} of String => Int32
          property evidence : String? = nil
        end

        getter detections = [] of Detection
        # The others, by (code, host).
        getter repeats = {} of {String, String} => Int32
        getter seen = 0

        @rows = {} of {String, String} => Row
        @proved = {} of {String, String} => Store::Severity

        def add(d : Detection) : Nil
          @seen += 1
          key = {d.code, d.host}
          row = @rows[key] ||= Row.new
          d = Scan.lean(d, @proved)
          news = !d.proof.nil?
          news = true if row.urls.size < Store::PROBE_AFFECTED_CAP && row.urls.add?(d.url)
          news = true if raises?(row, d)
          news = true if adds_evidence?(row, d)
          if news
            @detections << d
          else
            @repeats[key] = (@repeats[key]? || 0) + 1
          end
        end

        private def raises?(row : Row, d : Detection) : Bool
          origin = Store.settled_evidence(d.url)
          severity = d.severity.value
          best = row.best[origin]?
          return false if best && best >= severity
          # A rise from another origin ends what the check had settled, and then a more severe one
          # that it had held down counts after all, the next time it comes in.
          row.best.reject! { |_, other| other > severity }
          row.best[origin] = severity
          true
        end

        private def adds_evidence?(row : Row, d : Detection) : Bool
          known = row.evidence
          merged = Store.accumulate_evidence?(d.code) ? Store.merge_evidence(known, d.evidence) : (known || d.evidence)
          return false if merged == known
          row.evidence = merged
          true
        end
      end
    end
  end
end
