require "../fuzz/engine"
require "../media_type"
require "../plural"
require "../redact/headers"
require "../repeater/exchange_meta"
require "../session_refresh/hook"
require "./body_diff"
require "./bounce"
require "./content"
require "./envelope"
require "./identity"
require "./redirect"
require "./refusal"
require "./told"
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

        # `reading`: the request asked for a page and did nothing.
        def initialize(@result, head_request : Bool, url : String, first : Answer?, @reading : Bool = true)
          @body = ResponseSummary.decoded_body(@result)
          alike = first.summary if first && @body && first.body == @body
          @summary = ResponseSummary.of(@result, head_request, url: url, body: @body, alike: alike)
        end

        # Every run of letters and digits in it, tags and keys included, and the ones its reader sees.
        getter values : Set(Bytes) { text_body.try { |b| Authorize.values(b) } || Set(Bytes).new }
        getter content : Set(Bytes) { text_body.try { |b| Content.values(b) } || Set(Bytes).new }
        # What is its own of it, and what its scripts get instead.
        getter told : Told { Told.new(text_body || Bytes.empty) }
        getter unseen : Set(Bytes) { text_body.try { |b| Content.unseen(b) } || Set(Bytes).new }
        # What the content stands in: the keys of a document, the tags of a page.
        getter frame : Set(Bytes) { values - content }
        getter? sign_in_form : Bool { Refusal.sign_in_form?(@body) }
        getter? app_shell : Bool { Refusal.app_shell?(@body) }
        # Its JSON with the keys in order.
        getter sorted : Bytes? { @body.try { |b| Content.sorted_json(b) } }
        private getter read_bounce : {Bounce?} { {Bounce.read(@body)} } # nil is an answer too
        getter said : String { @body.try { |b| Content.text(b) } || "" }
        getter? denies : Bool { @reading ? Refusal.turns_away?(words) : Refusal.denies?(words) && !Refusal.carried_out?(words) }

        private def words : String
          bounce.try(&.said) || said
        end

        # A page that is a denial and nothing else. A longer one, or one with data in it, mentions the
        # words: a ticket about a login, an audit log. JSON is `Envelope`'s to read.
        def denial_page? : Bool
          return false if words.bytesize > DENIAL_MAX || !denies?
          body = @body || return false
          return false if document? || Overlap.of(told.values, told.values).numbers_total > 1
          Markup.page?(body) || said.strip.lines.size == 1 # and no CSV
        end

        # JSON, by its first byte.
        def document? : Bool
          @body.try(&.[0].in?(0x7b_u8, 0x5b_u8)) || false # { [
        end

        def bounce : Bounce?
          read_bounce[0]
        end

        # Does it only send the browser on? A small page with a number on it may be a popup that does so
        # when it is closed.
        getter? hop : Bool { !bounce.nil? && !told.number? }

        def empty? : Bool
          @body.nil? && !@summary.entity_suppressed?
        end

        # Nothing in it that anybody could be refused, or be given.
        def blank? : Bool
          empty? || @summary.blank?
        end

        private def text_body : Bytes?
          @body.try { |b| Content.binary?(b) ? nil : Content.window(b) }
        end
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
                     @capture : Store::FlowDetail?, @patience : Patience)
        # Trials that a second answer from the baseline can settle.
        @open = [] of Open
      end

      # `at`: the trial's place in `trials`. `sorted`: its JSON matched only with the keys in order.
      private record Open, at : Int32, answer : Answer, sorted : Bool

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

      # Why the next identity is not asked, or nil when it is. Without an answer from the baseline
      # there is nothing to judge the others by, and a host that is down would hold each of them for a
      # whole timeout. A request gori itself refused costs nothing, and the others' refusals are worth
      # counting.
      def pointless : String?
        base, _ = @baseline || return (Patience::SILENT if @patience.silent?)
        return base.summary.error if base.not_asked?
        # One that broke off has a status, and the others may still show something.
        Trial::NOT_ASKED if base.summary.error && base.sent? && base.response_head.nil?
      end

      # Record an identity that is not asked for that reason.
      def leave_out(id : Identity, why : String) : Nil
        gen = Env::Generation.for_dial(@origin.host, @origin.scheme)
        bytes = SessionSlot.overlay_wire(@request, Authorize.resolve_without_report(id, gen))
        summary = ResponseSummary.new(nil, nil, 0_u64, error: why)
        trial = Trial.new(id.name, id.baseline?, Repeater::ExchangeMeta.of(nil, nil, nil, why),
          id.baseline? ? Verdict::Baseline : Verdict::Error, nil, summary, bytes, nil, nil)
        @baseline ||= {trial, Answer.new(Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, why), false, @url, nil)} if id.baseline?
        add(trial)
      end

      # Ask the baseline once more, when an identity got its page with other values in it and only
      # that can say which values change on every request. The last send of the flow, so a
      # timestamp the others got lies between the baseline's two.
      #
      # A GET only: it is one more run of whatever the request does. An endpoint whose answers
      # never differ this way costs nothing, and neither does one where the capture already shows a
      # value that stands still for the baseline and is another for the identity.
      def settle : Nil
        base, first = @baseline || return
        @open.reject! do |open|
          report = report_with(first, open, earlier(open)) || next false
          next false unless report.mostly_stable? && report.fixed > (just_captured? ? COUNTERS : 0)
          conclude(open, settled(report, trials[open.at].note), base.request)
          true
        end
        return if @open.empty?
        again = @baseline_id.try { |id| ask(id, base.request) } || return
        @repeats += 1
        again = nil unless again.summary.status == first.summary.status
        @open.each do |open|
          report = report_with(first, open, open.sorted ? again.try(&.sorted) : again.try(&.body))
          conclude(open, settled(report, trials[open.at].note), base.request)
        end
      end

      private def conclude(open : Open, judged : {Verdict, String?}, base : Bytes) : Nil
        verdict, note = judged
        trial = trials[open.at]
        note = with_kept(note, base, trial.request) if verdict.same?
        trials[open.at] = trial.copy_with(verdict: verdict, note: note)
      end

      # The captured body in the form `open` was compared in.
      private def earlier(open : Open) : Bytes?
        open.sorted ? captured_sorted : captured
      end

      # A clock or a counter on the page can have stood still between a capture from a moment ago and
      # the baseline, and then have moved for the others. Another user's page differs in more than that.
      private def just_captured? : Bool
        @capture.try { |c| Time.utc.to_unix_ms * 1000 - c.row.created_at < JUST_US } || false
      end

      JUST_US  = 10_i64 * 60 * 1_000_000
      COUNTERS = 2

      private def report_with(first : Answer, open : Open, third : Bytes?) : BodyDiff::Report?
        one = open.sorted ? first.sorted : first.body
        other = open.sorted ? open.answer.sorted : open.answer.body
        BodyDiff.compare(one, other, third) if one && other && third
      end

      private def settled(report : BodyDiff::Report?, note : String?) : {Verdict, String?}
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
        page = @url.partition('?')[0]
        result = @patience.send(safe?, -> { @repeats += 1; nil }, {id.name, page}) { backend.send(bytes, Fuzz::Backend.all_verbatim(bytes)) }
        @blocked += backend.blocked - before
        @blocked_reason ||= backend.blocked_reason if backend.blocked > before
        return nil if result.nil? || result.error == Gori::Outbound::BUDGET_STOPPED_ERROR
        @patience.heard(page, result) if id.baseline?
        Answer.new(result, @method == "HEAD", @url, @baseline.try(&.[1]), safe?)
      end

      # What the capture shows about the baseline's answer and the answer alone cannot: the
      # recorded request got a page, and the same request is now turned away or left without data.
      private def read_baseline(answer : Answer) : Nil
        capture = @capture || return
        summary = answer.summary
        status = summary.status
        return if status.nil? || summary.denied?
        return unless (200..299).includes?(capture.row.status || 0)
        if status // 100 == 3 && status != 304
          answer.summary = summary.refused("was redirected, where the capture was answered #{capture.row.status}")
        elsif answer.sign_in_form? && Round.captured_form(capture) == false
          answer.summary = summary.refused("answered with a sign-in page, where the capture was not")
        elsif why = lost(answer)
          answer.summary = summary.refused("#{why}, where the capture was not")
        end
      end

      # What the capture was answered with, when all of it is there.
      private getter captured : Bytes? do
        @capture.try do |capture|
          body = capture.response_body
          next if body.nil? || body.empty? || capture.response_body_truncated?
          decoded = Proxy::Codec::ContentDecode.decode(capture.response_head, body)[0] || body
          decoded unless decoded.empty?
        end
      end

      private getter captured_sorted : Bytes? do
        captured.try { |body| Content.sorted_json(body) if body.size <= JSON_MAX }
      end

      # The start of what the capture was answered with, and the size of all of it.
      private getter captured_start : {Bytes, Int32}? do
        captured.try { |body| {body, body.size} } || @capture.try(&.response_start)
      end

      # How the baseline is turned away now by a page, as a predicate, when it is much less than what
      # the capture was answered with.
      private def lost(answer : Answer) : String?
        was, size = captured_start || return nil
        body = answer.body
        return nil if body.nil? || !Markup.page?(body)
        if records?(was) && !Content.xml?(body) && Overlap.of(Content.values(was), answer.content).percent <= ANOTHER_SHARE
          return "answered with a page"
        end
        lost_page(was, answer) if size > body.size && Markup.page?(was)
      end

      private def lost_page(was : Bytes, answer : Answer) : String?
        if answer.bounce
          return Bounce.read(was) ? nil : "was sent elsewhere by a script"
        end
        return nil if Refusal.denies?(Content.text(was))
        held = Overlap.of(Content.values(was), answer.content)
        if answer.denies? && held.little?
          "answered with a page that says it was refused"
        elsif held.percent <= ANOTHER_SHARE && Overlap.of(frame_of(was), answer.values).percent <= FRAME_SHARE
          "answered with another page"
        end
      end

      # A document or a file, and no page: JSON, XML, or lines of text.
      private def records?(body : Bytes) : Bool
        return Content.xml?(body) if Markup.page?(body)
        body[0].in?(0x7b_u8, 0x5b_u8) || !!body.index(0x0a_u8).try { |at| at + 1 < body.size } # { [ \n
      end

      private def frame_of(body : Bytes) : Set(Bytes)
        window = Content.window(body)
        Authorize.values(window) - Content.values(window)
      end

      # The baseline's own answer is all but empty beside its capture. Its data may have changed, or
      # its session run out: a match with what is left is no finding either way.
      private def faded?(first : Answer) : Bool
        was, size = captured_start || return false
        body = first.body
        return true if first.document? && first.told.envelope? && record?(was)
        return false if size <= (body.try(&.size) || 0)
        return !Envelope.read(was).try(&.blank?) if first.blank?
        return false if body.nil? || body.size > size * FADED
        # A list with other rows in it than then, and fewer of them.
        return false if !Markup.page?(body) && Overlap.of(frame_of(was), first.values).percent > STEADY_SHARE
        Overlap.of(Content.values(Content.window(was)), first.content).little?
      end

      # Did the capture hold any data, where all there is now stands under an envelope's own names?
      private def record?(was : Bytes) : Bool
        !Envelope.read(was).try(&.failed?) && !Told.new(Content.window(was)).data.empty?
      end

      # A page this much smaller than its capture is looked at for what it lost.
      FADED = 0.7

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

      # A run and the tab hold every flow they replay. Of a larger body than this they keep what
      # tells that a baseline has lost its session since: whether it was a sign-in form, and its start.
      CAPTURE_KEPT  = 256 * 1024
      CAPTURE_START = 32 * 1024

      def self.lean(detail : Store::FlowDetail) : Store::FlowDetail
        return detail if (detail.response_body.try(&.size) || 0) <= CAPTURE_KEPT
        slim = detail.without_response_body
        slim.sign_in_form = captured_form(detail)
        body = detail.response_body
        if body && !detail.response_body_truncated?
          decoded = Proxy::Codec::ContentDecode.decode(detail.response_head, body)[0] || body
          slim.response_start = {decoded[0, {decoded.size, CAPTURE_START}.min].dup, decoded.size} unless decoded.empty?
        end
        slim
      end

      private def judge(id : Identity, answer : Answer, bytes : Bytes) : {Verdict, String?}
        if id.baseline?
          return {Verdict::Baseline, denied_note(answer)}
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

      private def denied_note(answer : Answer) : String?
        said = answer.summary.denial
        return said if said.nil? || answer.summary.barrier
        # The capture was answered like this too.
        return said if answer.body ? captured == answer.body : false
        "#{said}: its session may have expired"
      end

      # What the two bodies add to the verdict their summaries came to.
      private def weigh(first : Answer, answer : Answer, verdict : Verdict, note : String?) : {Verdict, String?}
        case verdict
        when .same?
          why = nothing_to_refuse(first)
          why ? {Verdict::Review, why} : {verdict, note}
        when .review?
          note ? {verdict, leaked(first, answer) || note} : explain(first, answer)
        when .different?
          (why = doubt(first, answer, note)) ? {Verdict::Review, why} : {verdict, note}
        else
          {verdict, note}
        end
      end

      # Why an answer that the summaries call a refusal may not be one.
      private def doubt(first : Answer, answer : Answer, note : String?) : String?
        status = answer.summary.status || return nil
        return holding(first, answer, note || "answered #{status}") if status // 100 == 2
        if !safe? && served?(first) && spent?(status, answer.said)
          return "answered #{status}, which may be because the baseline's own request came first and was carried out"
        end
        leaked(first, answer)
      end

      # What an action answers the second time: it is gone, it is there already, it is done.
      SPENT = {400, 404, 409, 410, 412, 422}
      # What works once is refused in the words of a denial.
      ONCE = /\b(?:tokens?|otp|link)\b|토큰|인증번호|링크/i

      private def spent?(status : Int32, said : String) : Bool
        return false unless SPENT.includes?(status)
        return false if status.in?(404, 410) && @method.in?("PUT", "PATCH") # neither removes what it is about
        !Refusal.denies?(said) || said.matches?(ONCE)
      end

      # `said`, and how much of the baseline's answer came with it, when that is more than the frame
      # of the site. No body is a refusal while it holds what the baseline got, whether it shows it or
      # a script or an attribute has it.
      private def holding(first : Answer, answer : Answer, said : String) : String?
        return nil if first.hop?
        base = first.told.values
        shown = Overlap.of(first.document? ? base - asked : base, answer.document? ? answer.told.values : answer.values)
        little = first.document? && answer.document? ? shown.next_to_none? : shown.little?
        if !little || (!answer.document? && Overlap.of(first.told.plain, answer.content).third_of_the_words?)
          return "#{said}, and holds #{shown.percent}% of the values in the baseline's"
        end
        if kept = given(first, answer)
          return "#{said}, and holds #{Gori.plural(kept, "value")} of the baseline's data"
        end
        # A page that shows few numbers may leave them to a script.
        if shown.numbers_total < Overlap::NUMBERS_MIN && Overlap.of(first.unseen, answer.unseen).some_numbers?
          "#{said}, and holds some of the baseline's data in its scripts"
        end
      end

      # How many of the baseline's own values the answer gives away (`Told#gives`). nil for none.
      private def given(first : Answer, answer : Answer) : Int32?
        kept = answer.told.gives(first.told, asked, shown: answer.bounce ? answer.values : answer.told.values)
        kept if kept > 0
      end

      private getter asked : Set(Bytes) { Authorize.values(@url.to_slice) }

      # Why a match with this baseline is no finding: its answer holds nothing that one identity
      # could be refused.
      private def nothing_to_refuse(first : Answer) : String?
        return "OPTIONS describes the endpoint, not its data, and answers everybody alike" if @method == "OPTIONS"
        return nil unless served?(first) && !first.summary.entity_suppressed?
        # An action answers with as little when it succeeds.
        return HOLLOW_NOTE if @method == "GET" && hollow?(first)
        return SHELL_NOTE if first.app_shell?
        return "the page itself says that access is refused" if first.denial_page?
        # "Saved." and back to the list is how an action answers.
        return "a page that only sends the browser on; test the one it leads to" if safe? && first.hop?
        return FADED_NOTE if faded?(first)
        "the sign-in page, which everybody gets" if sign_in_page?(first)
      end

      # By its path as well as its form: a settings page can hold one password field too.
      private def sign_in_page?(first : Answer) : Bool
        path = Redirect.parse(@url).try(&.path) || return false
        SignIn.page?(path) && first.sign_in_form?
      end

      SHELL_NOTE  = "an app shell with no data in the page: test the API requests it makes"
      HOLLOW_NOTE = "the baseline's own answer holds no data: a match shows nothing, unless the request itself does something"
      FADED_NOTE  = "the baseline itself did not get what its capture holds: its session may have expired"
      # A denial page has this little to say. A longer one mentions the words.
      DENIAL_MAX = 1024
      # A tracking pixel.
      PIXEL_MAX = 128

      private def hollow?(first : Answer) : Bool
        return true if first.blank?
        body = first.body
        return false unless body && body.size <= PIXEL_MAX && Content.binary?(body)
        MediaType.of(first.result.head).try(&.starts_with?("image/")) || false
      end

      # Two 2xx answers with other bodies.
      private def explain(first : Answer, answer : Answer) : {Verdict, String?}
        return {Verdict::Review, nil} if !served?(first) || first.summary.entity_suppressed?
        return {Verdict::Review, "the answer was cut short"} if answer.result.incomplete? && !answer.result.bounded
        without_data(first, answer) || same_page(first, answer) || sent_on(first, answer) ||
          turned_away(first, answer) || apart(first, answer)
      end

      # An answer with nothing in it, on either side.
      #
      # For a safe method, one without data where the baseline got some is a refusal. An action may
      # have been carried out all the same, or have failed because the baseline had just done it.
      private def without_data(first : Answer, answer : Answer) : {Verdict, String?}?
        none, failed = answer.blank?, answer.summary.failed?
        return beside_none(answer) if first.blank?
        return nil unless none || failed
        note = failed ? ResponseSummary::FAILED_NOTE : "answered with no data, where the baseline got some"
        why = holding(first, answer, note)
        {safe? && why.nil? ? Verdict::Different : Verdict::Review, why || note}
      end

      # The same when the baseline's answer is empty. nil for a page that sends the identity away.
      private def beside_none(answer : Answer) : {Verdict, String?}?
        return {Verdict::Review, "neither answer holds any data"} if answer.blank?
        return {Verdict::Review, ResponseSummary::FAILED_NOTE} if answer.summary.failed?
        return nil if answer.bounce || answer.app_shell? || answer.sign_in_form? || answer.denies?
        {Verdict::Review, "answered with data, where the baseline got none"}
      end

      private def safe? : Bool
        Passive::SAFE_METHODS.includes?(@method)
      end

      private def sent_on(first : Answer, answer : Answer) : {Verdict, String?}?
        bounce = answer.bounce || return nil
        landing = Redirect.resolve(@url, bounce.target)
        if bounce.reload? || Redirect.same_page?(@url, landing)
          return {Verdict::Review, "answered with a page that only loads itself again, as a check for a browser does"}
        end
        sign_in = bounce.sign_in? || landing.try { |uri| SignIn.page?(uri.path) } || false
        note = sign_in ? SIGN_IN_NOTES[0] : "was sent elsewhere by a script"
        if why = holding(first, answer, note)
          return {Verdict::Review, why}
        end
        return {Verdict::Different, note} if answer.denies? && !first.denies?
        return {Verdict::Review, "both are pages that only send the browser on"} if first.hop?
        {carried_out?(sign_in, bounce.said) ? Verdict::Review : Verdict::Different, note}
      end

      # "Saved." and back to the list, or "Password changed." and to a new sign-in: how an action
      # answers when it is done, where the baseline was answered in another way.
      private def carried_out?(sign_in : Bool, said : String) : Bool
        !safe? && (!sign_in || Refusal.carried_out?(said))
      end

      SIGN_IN_NOTES = {"was sent to sign in by a script", "answered with a sign-in page"}

      # A page that says so itself. It counts as a refusal when next to none of the baseline's page
      # is in it: one can also ask for a sign-in beside everything it gives away.
      private def turned_away(first : Answer, answer : Answer) : {Verdict, String?}?
        said = if answer.sign_in_form? && !first.sign_in_form?
                 SIGN_IN_NOTES[1]
               elsif answer.denies? && !first.denies?
                 "answered with a body that says it was refused"
               elsif answer.app_shell? && !first.app_shell?
                 "answered with an app shell, which holds no data"
               end
        return nil unless said
        why = holding(first, answer, said)
        why ||= said if carried_out?(true, answer.said)
        why ? {Verdict::Review, why} : {Verdict::Different, said}
      end

      # The same page or document, with some other values in it.
      private def same_page(first : Answer, answer : Answer) : {Verdict, String?}?
        if pair = pair_of(first, answer)
          return {Verdict::Same, SAME_JSON_NOTE} if pair[0].differing.zero?
          return {Verdict::Review, SHELL_NOTE} if first.app_shell?
          @open << Open.new(trials.size, answer, pair[1]) if @method == "GET"
          return {Verdict::Review, Judge.changed_note(pair[0].differing)}
        end
        {Verdict::Same, SAME_JSON_NOTE} if same_json?(first, answer)
      end

      SAME_JSON_NOTE = "the same JSON, spelled in another order or spacing"

      # The two bodies value by value, when they are one page or one document: as they are, or with
      # the keys of a JSON one in order. And which of the two.
      private def pair_of(first : Answer, answer : Answer) : {BodyDiff::Report, Bool}?
        one, other = first.body, answer.body
        return nil if one.nil? || other.nil?
        if report = BodyDiff.compare(one, other)
          return report.mostly_stable? ? {report, false} : nil
        end
        return nil unless json?(one, other) && Overlap.of(first.content, answer.content).percent >= SAME_DOCUMENT
        one, other = first.sorted, answer.sorted
        report = BodyDiff.compare(one, other) if one && other
        {report, true} if report && report.mostly_stable?
      end

      # Percent of the values that two spellings of one document share, a few fresh ones aside.
      SAME_DOCUMENT = 75

      # Two answers that are not one page.
      private def apart(first : Answer, answer : Answer) : {Verdict, String?}
        if Judge.similar_only?(first.summary, answer.summary)
          return {Verdict::Review, Judge.similar_note(first.values, answer.values)}
        end
        return {Verdict::Review, nil} if first.content.empty? || answer.content.empty?
        percent = Overlap.of(first.content, answer.content).percent
        if percent <= ANOTHER_SHARE && another_page?(first, answer)
          return {Verdict::Different, "answered with another page, which holds next to nothing of the baseline's"}
        end
        {Verdict::Review, "another page or record: it holds #{percent}% of the values in the baseline's"}
      end

      # Not the baseline's page, nor one of its kind with somebody else's rows in it: next to none of
      # its tags or keys are there. What there is comes mostly from elsewhere, because a few of its rows
      # are next to nothing of a long list. The capture has to show that the page stands still for the
      # baseline: one that is made up afresh each time looks just like this.
      private def another_page?(first : Answer, answer : Answer) : Bool
        was = captured || return false
        return false if Overlap.of(answer.content, first.content).percent > STEADY_SHARE || given(first, answer)
        return false if first.values.size < ANOTHER_MIN || first.frame.empty?
        return false if Overlap.of(first.frame, answer.values).percent > FRAME_SHARE
        Overlap.of(first.values, Authorize.values(was)).percent >= STEADY_SHARE
      end

      ANOTHER_MIN   = 20
      ANOTHER_SHARE = 10
      STEADY_SHARE  = 50
      # Any two pages are made of the same few tags.
      FRAME_SHARE = 33

      # The baseline's own page under a refusal's status, give or take a fresh token or the name in
      # its menu (`Judge.across_classes` has the identical one).
      private def leaked(first : Answer, answer : Answer) : String?
        one, other = first.body, answer.body
        return nil if one.nil? || other.nil? || !served?(first) || served?(answer)
        if first.document? && answer.document?
          kept = given(first, answer) || return nil
          return Judge.leak_note(answer.summary) if BodyDiff.compare(one, other).try(&.mostly_stable?)
          return "answered #{answer.summary.status}, with #{Gori.plural(kept, "value")} of the baseline's data"
        end
        return nil if other.size * 2 < one.size
        return Judge.leak_note(answer.summary) if BodyDiff.compare(one, other).try(&.mostly_stable?)
        overlap = Overlap.of(first.content, answer.content)
        return nil unless repeats?(first, answer, overlap)
        "answered #{answer.summary.status}, with #{overlap.percent}% of the values in the baseline's page"
      end

      private def repeats?(first : Answer, answer : Answer, overlap : Overlap) : Bool
        return true if overlap.half?
        # A refusal in JSON holds nothing of the document it refuses.
        return overlap.shared >= RECORD_MIN && overlap.half_the_words? if first.document? && answer.document?
        overlap.nearly_all? && (first.denies? || !answer.denies?)
      end

      RECORD_MIN = 3

      private def served?(answer : Answer) : Bool
        answer.summary.status.try(&.//(100)) == 2 && !answer.summary.denied?
      end

      JSON_MAX = 1024 * 1024

      private def same_json?(first : Answer, answer : Answer) : Bool
        one, other = first.body, answer.body
        return false if one.nil? || other.nil? || !json?(one, other) || first.content != answer.content
        JSON.parse(String.new(one)) == JSON.parse(String.new(other))
      rescue JSON::ParseException
        false
      end

      private def json?(one : Bytes, other : Bytes) : Bool
        {one, other}.all? { |body| body.size <= JSON_MAX && body[0].in?(0x7b_u8, 0x5b_u8) } # { [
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
