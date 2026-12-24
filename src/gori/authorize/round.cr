require "../fuzz/engine"
require "../plural"
require "../redact/headers"
require "../repeater/exchange_meta"
require "../session_refresh/hook"
require "./body_diff"
require "./identity"
require "./redirect"
require "./refusal"
require "./verdict"
require "../proxy/codec/content_decode"

module Gori
  module Authorize
    # The sends of ONE flow and what each answer comes to, for `Engine#run`: the baseline first,
    # every other identity judged against it as it answers, and then `settle`.
    class Round
      # One answer while its flow is being judged: its body decoded once, and dropped with the round.
      private class Answer
        getter result : Repeater::Result
        getter body : Bytes?
        property summary : ResponseSummary

        def initialize(@result, head_request : Bool, url : String, first : Answer?)
          @body = ResponseSummary.decoded_body(@result)
          alike = first.summary if first && @body && first.body == @body
          @summary = ResponseSummary.of(@result, head_request, url: url, body: @body, alike: alike)
        end

        getter values : Set(Bytes) { @body.try { |b| Authorize.values(b) } || Set(Bytes).new }
        getter? sign_in_form : Bool { Refusal.sign_in_form?(@body) }
        getter? app_shell : Bool { Refusal.app_shell?(@body) }
      end

      getter trials = [] of Trial
      # The baseline asked again (`settle`).
      getter repeats = 0
      # Sends the scope gate refused, and why the first one was.
      getter blocked = 0_i64
      getter blocked_reason : String?

      @baseline : {Trial, Answer}?
      @baseline_id : Identity?

      # `capture`: the flow, when the request sent is the one it holds.
      def initialize(@request : Bytes, @backend_for : Proc(Identity, Bytes, Fuzz::Backend), @origin : Fuzz::Origin,
                     @method : String, @url : String, @similar : Verdict,
                     @capture : Store::FlowDetail?)
        # Trials that a second answer from the baseline can settle, by their place in `trials`.
        @open = [] of {Int32, Answer}
      end

      # Send one identity's overlaid request and add its Trial. The baseline itself gets
      # `Verdict::Baseline`; its summary anchors the others' verdicts and its meta their deltas
      # (both wire-size, so they agree). nil when a stop ended the wait to send it.
      def send(id : Identity) : Trial?
        # RESOLVED first: a `$NAME` in this identity's own header value expands out of this
        # identity's binding table. Nothing downstream will do it — `all_verbatim` below stops
        # the message-level pass, and `Engine.live` turns the active-slot overlay off precisely
        # so these bytes stay this identity's. See `Authorize.resolve`.
        # The mint context names the dial, so a `$GEN.USER_AGENT` in the identity's headers
        # agrees with the TLS preset the replay presents (#1153). Authorize has no per-send
        # preset: the destination rule decides.
        # The IDENTITY's before-send refresh (#1233), keyed on its own name: this sender wears no
        # active slot (`live`), so every slot a trial goes out as is asked about in turn. An
        # identity no slot registers (an `--identities` file, the built-in baseline) has no
        # policy and is a no-op. It acts BEFORE the send and reads no response, so a 401 here is
        # still the verdict — never a reason to log in again and retry.
        SessionRefresh.before_send(id.name)
        gen = Env::Generation.for_dial(@origin.host, @origin.scheme)
        bytes = SessionSlot.overlay_wire(@request, Authorize.resolve(id, gen))
        # Per identity, not only per flow: `Passive.any_identity_changes?` skips a flow when NO
        # identity changes it, and lets one through when ANY does — so the rest still reach here.
        if !id.baseline? && @baseline.try { |(base, _)| bytes == base.request }
          return add(Trial.new(id.name, false, Repeater::ExchangeMeta.of(nil, nil, nil, nil),
            Verdict::NoEffect, nil, ResponseSummary.new(nil, nil, 0_u64), bytes, nil, nil))
        end
        sent_at = Time.utc
        blocked = @blocked
        answer = ask(id, bytes) || return nil
        read_baseline(answer) if id.baseline?
        verdict, note = judge(id, answer, bytes)
        result, summary = answer.result, answer.summary
        # Wire size for the readout (raw body), not the decoded size the verdict uses.
        meta = Repeater::ExchangeMeta.of(result.response.try(&.status) || summary.status,
          result.body.try(&.size.to_i64), result.duration_us, result.error)
        delta = @baseline.try { |(base, _)| Repeater::ExchangeMeta.delta(base.meta, meta) } unless id.baseline?
        trial = Trial.new(id.name, id.baseline?, meta, verdict, delta, summary, bytes,
          result.head.empty? ? nil : result.head, shared(result.body), note: note,
          exchange: Trial::Exchange.new(sent_at, refused: @blocked > blocked,
            incomplete: result.incomplete? && !result.bounded))
        if id.baseline?
          @baseline ||= {trial, answer}
          @baseline_id ||= id
        end
        add(trial)
      end

      # Ask the baseline once more, when an identity got its page with other values in it and only
      # that can say which values change on every request. The last send of the flow, so a
      # timestamp the others got lies between the baseline's two.
      #
      # A GET only: it is one more run of whatever the request does. An endpoint whose answers
      # never differ this way costs nothing.
      def settle : Nil
        base, first = @baseline || return
        return if @open.empty?
        again = @baseline_id.try { |id| ask(id, base.request) } || return
        @repeats += 1
        second = again.body if again.summary.status == first.summary.status
        @open.each do |(index, answer)|
          trial = trials[index]
          verdict, note = settled(first, answer, second, trial.note)
          note = with_kept(note, base.request, trial.request) if verdict.same?
          trials[index] = trial.copy_with(verdict: verdict, note: note)
        end
      end

      private def settled(first : Answer, answer : Answer, second : Bytes?, note : String?) : {Verdict, String?}
        one, other = first.body, answer.body
        report = BodyDiff.compare(one, other, second) if one && other && second
        return {Verdict::Review, note} unless report && report.mostly_stable?
        if report.fixed.zero?
          return {Verdict::Same, "the baseline's own page: only #{Gori.plural(report.moving, "value")} " \
                                 "#{report.moving == 1 ? "differs, and it changes" : "differ, and they change"} on every request"}
        end
        return {Verdict::Review, note} if report.shifting.zero?
        {Verdict::Review, "similar, not identical: #{Gori.plural(report.fixed, "value")} " \
                          "#{report.fixed == 1 ? "differs" : "differ"} from the baseline's, beyond what changes on every request"}
      end

      # The baseline's copy of a body that is the same: a run keeps every trial, and the identical
      # ones are what it is looking for.
      private def shared(body : Bytes?) : Bytes?
        first = @baseline.try(&.[1].result.body)
        first && first == body ? first : body
      end

      private def add(trial : Trial) : Trial
        @trials << trial
        trial
      end

      # Whole-buffer verbatim: the identity is already in these bytes, so gori's own session-binding
      # expansion must not ALSO rewrite them (the same reason Probe active marks its probes
      # evidence — see `Fuzz::Backend.all_verbatim`).
      private def ask(id : Identity, bytes : Bytes) : Answer?
        backend = @backend_for.call(id, bytes)
        before = backend.blocked
        result = backend.send(bytes, Fuzz::Backend.all_verbatim(bytes))
        @blocked += backend.blocked - before
        @blocked_reason ||= backend.blocked_reason if backend.blocked > before
        return nil if result.error == Gori::Outbound::BUDGET_STOPPED_ERROR
        Answer.new(result, @method == "HEAD", @url, @baseline.try(&.[1]))
      end

      # What the capture shows about the baseline's answer and the answer alone cannot: the
      # recorded request got a page, and the same request is now redirected or asked to sign in.
      private def read_baseline(answer : Answer) : Nil
        capture = @capture || return
        summary = answer.summary
        status = summary.status
        return if status.nil? || summary.denied?
        return unless (200..299).includes?(capture.row.status || 0)
        if status // 100 == 3 && status != 304
          answer.summary = summary.refused("was redirected, where the capture was answered #{capture.row.status}")
        elsif answer.sign_in_form? && captured_without_form?(capture)
          answer.summary = summary.refused("answered with a sign-in page, where the capture was not")
        end
      end

      private def captured_without_form?(capture : Store::FlowDetail) : Bool
        Round.captured_form(capture) == false
      end

      # Was the captured answer a sign-in form? nil for a body that was cut or not stored: the
      # form may be in what is missing.
      def self.captured_form(capture : Store::FlowDetail) : Bool?
        known = capture.sign_in_form?
        return known unless known.nil?
        body = capture.response_body
        return nil if body.nil? || body.empty? || capture.response_body_truncated?
        decoded, _ = Proxy::Codec::ContentDecode.decode(capture.response_head, body)
        Refusal.sign_in_form?(decoded || body)
      end

      # A run and the tab hold every flow they replay, and that form is all a round reads the
      # captured body for. A larger one is looked at now and not kept.
      CAPTURE_KEPT = 256 * 1024

      def self.lean(detail : Store::FlowDetail) : Store::FlowDetail
        return detail if (detail.response_body.try(&.size) || 0) <= CAPTURE_KEPT
        slim = detail.without_response_body
        slim.sign_in_form = captured_form(detail)
        slim
      end

      private def judge(id : Identity, answer : Answer, bytes : Bytes) : {Verdict, String?}
        if id.baseline?
          why = answer.summary.refusal
          return {Verdict::Baseline, why ? "#{why}: its session may have expired" : nil}
        end
        # No baseline was sent (shouldn't happen — order_baseline_first guarantees one), so
        # nothing to compare against.
        base, first = @baseline || return {Verdict::Review, nil}
        verdict, note = Judge.compare(first.summary, answer.summary, similar: @similar)
        # A caller that takes `similar` for `Same` checks the match with evidence of its own.
        return {verdict, note} unless @similar.review?
        verdict, note = weigh(first, answer, verdict, note)
        {verdict, verdict.same? ? with_kept(note, base.request, bytes) : note}
      end

      # What the two bodies add to the verdict their summaries came to.
      private def weigh(first : Answer, answer : Answer, verdict : Verdict, note : String?) : {Verdict, String?}
        case verdict
        when .same?
          why = nothing_to_refuse(first)
          why ? {Verdict::Review, why} : {verdict, note}
        when .review?
          note ? {verdict, note} : explain(first, answer)
        when .different?
          leaked?(first, answer) ? {Verdict::Review, Judge.leak_note(answer.summary)} : {verdict, note}
        else
          {verdict, note}
        end
      end

      # Why a match with this baseline is no finding: its answer holds nothing that one identity
      # could be refused.
      private def nothing_to_refuse(first : Answer) : String?
        return "OPTIONS describes the endpoint, not its data, and answers everybody alike" if @method == "OPTIONS"
        return SHELL_NOTE if first.app_shell?
        # By its path as well as its form: a settings page can hold one password field too.
        path = Redirect.parse(@url).try(&.path) || return nil
        "the sign-in page, which everybody gets" if SignIn.page?(path) && first.sign_in_form?
      end

      SHELL_NOTE = "an app shell with no data in the page: test the API requests it makes"

      # Two 2xx answers with other bodies.
      private def explain(first : Answer, answer : Answer) : {Verdict, String?}
        one, other = first.body, answer.body
        return {Verdict::Review, nil} if one.nil? || other.nil? || !served?(first) || !served?(answer)
        return {Verdict::Review, "answered with a sign-in page"} if answer.sign_in_form? && !first.sign_in_form?
        similar = Judge.similar_only?(first.summary, answer.summary)
        note = Judge.similar_note(first.values, answer.values) if similar
        return {Verdict::Same, "the same JSON, spelled in another order or spacing"} if same_json?(first, answer)
        if @method == "GET" && BodyDiff.compare(one, other).try(&.mostly_stable?)
          return {Verdict::Review, SHELL_NOTE} if first.app_shell?
          @open << {trials.size, answer}
        end
        {Verdict::Review, note}
      end

      # The baseline's own page under a refusal's status, give or take a fresh token
      # (`Judge.across_classes` has the identical one).
      private def leaked?(first : Answer, answer : Answer) : Bool
        return false unless served?(first) && !served?(answer)
        one, other = first.body, answer.body
        !!(one && other && BodyDiff.compare(one, other).try(&.mostly_stable?))
      end

      private def served?(answer : Answer) : Bool
        answer.summary.status.try(&.//(100)) == 2 && !answer.summary.denied?
      end

      JSON_MAX = 1024 * 1024

      private def same_json?(first : Answer, answer : Answer) : Bool
        one, other = first.body, answer.body
        return false if one.nil? || other.nil? || {one.size, other.size}.max > JSON_MAX
        return false unless {0x7b_u8, 0x5b_u8}.includes?(one[0]) && first.values == answer.values
        JSON.parse(String.new(one)) == JSON.parse(String.new(other))
      rescue JSON::ParseException
        false
      end

      # `note`, plus a credential of the baseline's that this identity still sent. The match may
      # then only say that this one is enough, not that the identity got in on its own.
      private def with_kept(note : String?, base : Bytes, bytes : Bytes) : String?
        ours = credentials(bytes)
        kept = credentials(base).select { |line| ours.includes?(line) }.map(&.[0]).uniq!
        return note if kept.empty?
        [note, "this identity still sent the baseline's #{kept.join(", ")}"].compact.join("; ")
      end

      private def credentials(request : Bytes) : Array({String, String})
        found = [] of {String, String}
        IO::Memory.new(request, false).each_line do |line|
          break if line.empty?
          name, colon, value = line.partition(':')
          found << {name.strip, value.strip} if !colon.empty? && Redact.sensitive_header?(name)
        end
        found
      end
    end
  end
end
