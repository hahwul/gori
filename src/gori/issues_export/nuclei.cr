require "../export/nuclei"
require "../evidence"
require "../retest"
require "../redact/wire"
require "../redact/headers"
require "../repeater/plan"
require "../retest/live_backend"
require "../entity"

module Gori
  module Issues
    module Export
      SESSION_NOTE = "session headers (Cookie, Authorization, API keys) are [REDACTED]; the request " \
                     "needs a live session to reproduce, so put one in or export with include-sensitive"

      # Where an issue's template request comes from, and what the operator said to expect.
      # `head`/`body` are the request the template sends: a flow's capture, or a variant step's
      # request as the retest would send it.
      private record NucleiSource,
        snap : Evidence::Snapshot,
        head : Bytes,
        body : Bytes?,
        target : String,
        assertion : Retest::Assertion,
        label : String,
        notes : Array(String) = [] of String

      # One issue as a Nuclei template, or the sentence saying why it has none. The request is
      # the retest's first runnable variant step when the issue has one (the operator's own
      # "this send re-verifies it", with its expected result), else the flow the issue was
      # filed from. Redaction follows SARIF: credential headers unless `include_sensitive`, and
      # bodies through `matcher` (`Redact::Policy.ambient`) when one is given.
      def self.nuclei(f : Store::Issue, store : Store, include_sensitive : Bool = false,
                      matcher : Redact::Matcher? = nil) : Gori::Export::Nuclei::Template | String
        plan = Retest.plan(store, f.id)
        src = nuclei_source(f, store, plan, include_sensitive)
        return src if src.is_a?(String)
        snap = src.snap
        notes = ["request: #{src.label}"] + src.notes
        status = nuclei_status(src.assertion, snap, notes) || return "#{src.label} has no response status to match on"
        wire = nuclei_wire(src, include_sensitive, matcher, notes)
        notes << "the stored request body was cut at the capture limit" if snap.request_truncated?
        setup = plan.count { |p| p.runnable? && p.role.setup? }
        notes << "the issue's retest runs #{Gori.plural(setup, "setup step")} first; this template sends one request" if setup > 0
        resp_head, resp_body = nuclei_response(snap, matcher)
        word = nuclei_word(src.assertion, snap, resp_head, resp_body, matcher, notes)
        check = Gori::Export::Nuclei::Check.new(wire, src.target, status, resp_head, resp_body, word,
          framed: snap.protocol.in?("HTTP/2", "HTTP/3"))
        meta = Gori::Export::Nuclei::Meta.new(f.id, f.title, f.severity.label, f.notes, f.cvss_score,
          f.cvss_vector? ? f.cvss : nil)
        Gori::Export::Nuclei.render(meta, check, notes)
      end

      private def self.nuclei_source(f : Store::Issue, store : Store, plan : Array(Retest::Planned),
                                     include_sensitive : Bool) : NucleiSource | String
        if step = plan.find { |p| p.runnable? && p.role.variant? }
          return variant_source(store, step, include_sensitive)
        end
        fid = f.flow_id || return "issue ##{f.id} has no evidence request; link a flow or add a retest variant step"
        d = store.get_flow(fid) || return "flow ##{fid} no longer exists"
        row = d.row
        head = Repeater::FlowRequest.export_head(d)
        NucleiSource.new(Evidence.from_flow(d), head, d.request_body,
          Repeater::FlowRequest.build_target(row.scheme, row.host, row.port), Retest::Assertion.none, "flow ##{fid}")
      end

      # The step's request as the retest sends it: `Repeater::Plan` with the retest's own options
      # (the draft pass: `$ENV` expansion, head CRLF, Content-Length), then the send seam's
      # binding pass without its session refresh. An evidence tab skips both, as the send does.
      # Nothing is dialled; the throwaway `Outbound` only satisfies the builder.
      #
      # Only under `include_sensitive`: an env or binding value can sit in the request line or
      # any header, where neither redaction pass looks, and `list_env` shows those values as
      # `[REDACTED]`. A redacted export keeps the draft's tokens as written and promotes its
      # hand-typed head to CRLF, nothing more.
      private def self.variant_source(store : Store, step : Retest::Planned, include_sensitive : Bool) : NucleiSource | String
        rid = step.step.ref_id
        rec = store.get_repeater_full(rid) || return "repeater ##{rid} no longer exists"
        snap = Evidence.from_repeater(rec) || return "repeater ##{rid} has never been sent; send it first"
        return "#{Evidence::DRIFT_REFUSAL}; send repeater ##{rid} again, then export" if snap.request_drifted?
        evidence = Repeater::DraftMarkers.evidence?(store, rec)
        plan = Repeater::Plan.build(Retest.plan_options(rec, nil, true, Retest::LiveBackend::DEFAULT_TIMEOUT,
          evidence: evidence), Gori::Outbound.cli(nil, false))
        wire, notes = evidence ? {plan.bytes, [] of String} : draft_wire(rec, plan, include_sensitive)
        return notes.first if wire.nil?
        at = Env.head_body_boundary(wire)
        NucleiSource.new(snap, wire[0, at], at < wire.size ? wire[at..] : nil,
          Repeater::FlowRequest.build_target(plan.scheme, plan.host, plan.port), step.assertion,
          "repeater ##{rid} (the retest's variant step)", notes)
      rescue ex : Repeater::PlanError
        "could not build repeater ##{rid}'s request as the retest sends it: #{ex.message}"
      end

      # `{wire, notes}`, or `{nil, [refusal]}`.
      private def self.draft_wire(rec : Store::RepeaterRecord, plan : Repeater::Plan,
                                  include_sensitive : Bool) : {Bytes?, Array(String)}
        rid = rec.id
        text = String.new(rec.request)
        unless include_sensitive
          kept = Env.regions(text).select(&.known).map { |r| text[r.start...r.stop] }.uniq!
          return {Env.normalize_wire(text), [] of String} if kept.empty?
          return {Env.normalize_wire(text), ["repeater ##{rid}'s #{kept.join(", ")} #{kept.size == 1 ? "is" : "are"} " \
                                             "left as written; fill #{kept.size == 1 ? "it" : "them"} in, or export with include-sensitive"]}
        end
        wire = plan.sender.predict(plan.bytes)
        unbound = Env.unbound(wire)
        unless unbound.empty?
          return {nil, ["repeater ##{rid} uses #{unbound.join(", ") { |n| Env.spell(n, Env::Namespace::Bind) }}, " \
                        "which has no value outside the session that bound it"]}
        end
        notes = wire == rec.request ? [] of String : ["repeater ##{rid}'s draft is built as the retest sends it ($ENV values, head line endings, Content-Length)"]
        {wire, notes}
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

      # A `json:<path>=<value>` expectation's value, only when the stored (redacted) response meets
      # it at that path: the value appearing somewhere else in the body says nothing. When the
      # raw response meets it but the redacted one does not, the profile withheld the value.
      private def self.nuclei_word(a : Retest::Assertion, snap : Evidence::Snapshot, head : Bytes?, body : Bytes?,
                                   matcher : Redact::Matcher?, notes : Array(String)) : String?
        return nil unless a.kind.json_equals?
        return a.value if meets?(a, snap, head, body)
        if matcher && meets?(a, snap, snap.response_head, snap.response_body)
          notes << "the retest's expected value is withheld by profile #{matcher.profile.name} in the stored response; " \
                   "export with include-sensitive to keep the word matcher"
        else
          notes << "the retest expects #{a} but the stored response does not meet it; no word matcher"
        end
        nil
      end

      private def self.meets?(a : Retest::Assertion, snap : Evidence::Snapshot, head : Bytes?, body : Bytes?) : Bool
        obs = Retest::Observation.new(status: snap.status, body: Entity.bytes(head, body))
        Retest.evaluate(a, obs, nil)[0].pass?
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
      private def self.nuclei_wire(src : NucleiSource, include_sensitive : Bool,
                                   matcher : Redact::Matcher?, notes : Array(String)) : String
        head, body = src.head, src.body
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
