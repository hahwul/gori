require "../export/nuclei"
require "../evidence"
require "../retest"
require "../redact/wire"
require "../redact/headers"

module Gori
  module Issues
    module Export
      SESSION_NOTE = "session headers (Cookie, Authorization, API keys) are [REDACTED]; the request " \
                     "needs a live session to reproduce, so put one in or export with include-sensitive"

      # Where an issue's template request comes from, and what the operator said to expect.
      private record NucleiSource,
        snap : Evidence::Snapshot,
        target : String,
        assertion : Retest::Assertion,
        label : String

      # One issue as a Nuclei template, or the sentence saying why it has none. The request is
      # the retest's first runnable variant step when the issue has one (the operator's own
      # "this send re-verifies it", with its expected result), else the flow the issue was
      # filed from. Redaction follows SARIF: credential headers unless `include_sensitive`, and
      # bodies through `matcher` (`Redact::Policy.ambient`) when one is given.
      def self.nuclei(f : Store::Issue, store : Store, include_sensitive : Bool = false,
                      matcher : Redact::Matcher? = nil) : Gori::Export::Nuclei::Template | String
        plan = Retest.plan(store, f.id)
        src = nuclei_source(f, store, plan)
        return src if src.is_a?(String)
        snap = src.snap
        notes = ["request: #{src.label}"]
        status = nuclei_status(src.assertion, snap, notes) || return "#{src.label} has no response status to match on"
        wire = nuclei_wire(snap, include_sensitive, matcher, notes)
        notes << "the stored request body was cut at the capture limit" if snap.request_truncated?
        setup = plan.count { |p| p.runnable? && p.role.setup? }
        notes << "the issue's retest runs #{Gori.plural(setup, "setup step")} first; this template sends one request" if setup > 0
        word = src.assertion.kind.json_equals? ? src.assertion.value : nil
        resp_head, resp_body = nuclei_response(snap, matcher)
        check = Gori::Export::Nuclei::Check.new(wire, src.target, status, resp_head, resp_body, word,
          framed: snap.protocol.in?("HTTP/2", "HTTP/3"))
        meta = Gori::Export::Nuclei::Meta.new(f.id, f.title, f.severity.label, f.notes, f.cvss_score,
          f.cvss_vector? ? f.cvss : nil)
        Gori::Export::Nuclei.render(meta, check, notes)
      end

      private def self.nuclei_source(f : Store::Issue, store : Store, plan : Array(Retest::Planned)) : NucleiSource | String
        if step = plan.find { |p| p.runnable? && p.role.variant? }
          rid = step.step.ref_id
          rec = store.get_repeater_full(rid) || return "repeater ##{rid} no longer exists"
          snap = Evidence.from_repeater(rec) || return "repeater ##{rid} has never been sent; send it first"
          return "#{Evidence::DRIFT_REFUSAL}; send repeater ##{rid} again, then export" if snap.request_drifted?
          scheme, host, port = Repeater::FlowRequest.parse_target(rec.target)
          return NucleiSource.new(snap, Repeater::FlowRequest.build_target(scheme, host, port),
            step.assertion, "repeater ##{rid} (the retest's variant step)")
        end
        fid = f.flow_id || return "issue ##{f.id} has no evidence request; link a flow or add a retest variant step"
        d = store.get_flow(fid) || return "flow ##{fid} no longer exists"
        row = d.row
        NucleiSource.new(Evidence.from_flow(d), Repeater::FlowRequest.build_target(row.scheme, row.host, row.port),
          Retest::Assertion.none, "flow ##{fid}")
      end

      # The stored response's status, narrowed to the retest's `status:` expectation only when
      # that response meets it: an expectation written for the FIXED state must not turn into a
      # template that fires on patched hosts.
      private def self.nuclei_status(a : Retest::Assertion, snap : Evidence::Snapshot,
                                     notes : Array(String)) : Gori::Export::Nuclei::Status?
        code = snap.status
        return nil unless code && code > 0
        return Gori::Export::Nuclei::Status.new(a.lo, a.hi) if a.kind.status? && a.lo <= code <= a.hi
        notes << "the retest expects #{a} but the stored response answered #{code}; the template matches #{code}" if a.kind.status?
        Gori::Export::Nuclei::Status.new(code, code)
      end

      # The response the word matcher is checked against: redacted like the request, so a
      # recorded value the profile withholds (a token) never becomes a `words:` entry.
      private def self.nuclei_response(snap : Evidence::Snapshot, matcher : Redact::Matcher?) : {Bytes?, Bytes?}
        body = snap.response_body
        m = matcher
        return {snap.response_head, body} unless m && body && !body.empty?
        clean = Redact::Wire.message(snap.response_head, body, m)
        {clean.head, clean.body}
      end

      # The request as the template sends it. A body profile rewrites the copy only when it
      # matched something or withheld the body whole (a multipart or binary body, which is what
      # Markdown and SARIF withhold too), so an untouched body keeps its captured framing (P7).
      private def self.nuclei_wire(snap : Evidence::Snapshot, include_sensitive : Bool,
                                   matcher : Redact::Matcher?, notes : Array(String)) : String
        head = Repeater::FlowRequest.export_head(snap.request_head, snap.request_body, snap.request_truncated?)
        body = snap.request_body
        if (m = matcher) && body && !body.empty?
          clean = Redact::Wire.message(head, body, m)
          if clean.result.withheld?
            notes << "the request body is withheld whole by profile #{m.profile.name}; the template sends its placeholder"
          elsif clean.count > 0
            notes << "#{Gori.plural(clean.count, "body value")} redacted by profile #{m.profile.name}"
          end
          head, body = clean.head, clean.body if clean.count > 0 || clean.result.withheld?
        end
        text, redacted = Redact.redact_head_with_status(String.new(head), include_sensitive)
        notes << SESSION_NOTE if redacted
        text + String.new(body || Bytes.empty)
      end
    end
  end
end
