require "../store/models"
require "./identity"

module Gori
  module Authorize
    # Which captured flows passive replay picks up, why it declines the rest, and how it keys
    # them. Passive puts real requests on a real target without anyone pressing a key, so what
    # it declines matters as much as what it takes — and every refusal is NAMED, because the
    # failure mode of an unattended feature is looking broken while working as designed.
    module Passive
      # Methods replayed without asking. A replayed POST/PUT/PATCH/DELETE runs the side effect
      # AGAIN, once per identity, and passive is unattended — the operator never gets to decide
      # that a second checkout, transfer or delete is acceptable. The manual queue takes any
      # method, because there a human chose the request.
      SAFE_METHODS = {"GET", "HEAD", "OPTIONS"}

      # Why this flow will not be replayed, or nil when it will be.
      #
      # `:no_effect` is the interesting one, and it replaced a "does the request carry a Cookie
      # or Authorization header?" test. That heuristic asked the wrong question twice over: it
      # missed APIs authenticating through `X-Api-Key` and friends, and on a site the operator
      # was not logged into it skipped everything while saying nothing.
      #
      # The exact question is whether any identity would CHANGE this request. If none does,
      # every trial sends identical bytes, the responses match by construction, and the row
      # reads `⚠ same` — a finding manufactured out of nothing. That is worse than skipping:
      # a public site would light up red on every page. Asking it this way also fixes itself
      # the moment the operator adds an identity that sets a session.
      def self.skip_reason(detail : Store::FlowDetail,
                           identities : Array(Identity)) : Symbol?
        row = detail.row
        return :incomplete unless row.state.complete?
        return :short_circuited if row.short_circuited? # gori answered it; no origin behind it
        return :unsafe_method unless SAFE_METHODS.includes?(row.method.upcase)
        return :no_effect unless any_identity_changes?(detail, identities)
        nil
      end

      # `skip_reason` plus the one rung only an UNATTENDED replay adds: a request gori itself
      # sent. Every explicit path — the TUI's manual queue, `gori run authorize 42`, MCP
      # `authorize_start{flow_ids}` — deliberately does NOT ask this, because there a person
      # pointed at that flow and replaying it is what they asked for.
      #
      # FIRST in the chain, ahead of `:incomplete`: it is the cheapest test and the most
      # specific answer. A repeater send that never completed is more usefully reported as
      # "sent by gori" than as "never completed", which reads like a target problem.
      def self.passive_skip_reason(detail : Store::FlowDetail,
                                   identities : Array(Identity)) : Symbol?
        return :gori_originated if gori_originated?(detail.row)
        skip_reason(detail, identities)
      end

      # Did gori itself put this request on the wire — a Repeater send, an agent's
      # `send_request`, a fuzz hit, a crawl?
      #
      # Passive replay is a lens on WHAT THE BROWSER TOUCHED, and a request the operator (or an
      # agent beside them) just made by hand is not that: replaying it says nothing they did not
      # already ask for, and it fans one keystroke out into a shadow request per identity. It is
      # also the marker that keeps this feature from feeding itself, now that the Repeater
      # records by default — `AuthorizeController`'s watcher comment used to say a self-loop was
      # impossible "because nothing writes them back with `insert_flow`", and that stopped being
      # true. Only `passive_skip_reason` consults it; a human who names a flow gets it replayed.
      #
      # An IMPORTED flow is deliberately not caught: gori never sent it, it describes a real
      # endpoint somebody captured, and replaying it is exactly what an operator handed a HAR
      # wants. `FlowSource::Kind#sent_by_gori?` draws that line once.
      #
      # A row whose provenance predates the column answers FALSE — it is replayed as before.
      # Those are overwhelmingly proxy captures (nothing else recorded by default when they were
      # written), and treating "not recorded" as "gori's own" would silently switch passive
      # replay off for every project captured with an older gori.
      def self.gori_originated?(row : Store::FlowRow) : Bool
        row.sent_by_gori?
      end

      # `skip_reason` for a request a HUMAN named — the TUI's manual queue, `gori run authorize
      # 42 --unsafe-methods`, MCP `unsafe_methods:true`. The only rung lifted is
      # `:unsafe_method`: there a person chose the request and accepted that the side effect
      # runs again, which is not a decision an unattended replay ever gets to make.
      #
      # Lifting that rung must NOT lift what comes after it. `skip_reason` is an ORDERED chain
      # and `:unsafe_method` is the third rung, so returning nil here would also skip the
      # fourth — `:no_effect` — and replay a flow no identity changes. Every trial then sends
      # byte-identical bytes, every verdict comes back `Same`, and the run reports a bypass it
      # manufactured; on an unsafe method that is the expensive version of the mistake, since
      # the POST runs again once per identity to prove nothing.
      def self.manual_skip_reason(detail : Store::FlowDetail,
                                  identities : Array(Identity)) : Symbol?
        reason = skip_reason(detail, identities)
        return reason unless reason == :unsafe_method
        any_identity_changes?(detail, identities) ? nil : :no_effect
      end

      # Does at least one NON-baseline identity produce different bytes than the baseline does?
      # Compared against the baseline rather than against the raw capture, because the baseline
      # may itself carry an overlay — what a run compares is baseline-vs-other, so that is what
      # decides whether there is anything to compare.
      #
      # Over RESOLVED overlays, which is the same question asked about the bytes
      # `Engine#send_one` will actually put on the wire. The canonical two-identity setup
      # — `admin` and `victim`, both `Cookie: sid=$SESSION`, each claiming the same extract rule
      # and holding its own token — is character-for-character identical UNRESOLVED, so asking
      # before expansion answered `:no_effect` and declined the one shape this tool exists for.
      #
      # `Authorize.resolve_without_report` and NOT `Authorize.resolve`: this is a PREDICATE, and
      # the report belongs to the seam that sends. See that method for what reporting from here
      # put in a run summary.
      def self.any_identity_changes?(detail : Store::FlowDetail,
                                     identities : Array(Identity)) : Bool
        each_changing_identity(detail, identities) { return true }
        false
      end

      # How many identities besides the baseline change this flow: the ones `Engine#send_one`
      # sends rather than records as `NoEffect`.
      def self.changing_identity_count(detail : Store::FlowDetail, identities : Array(Identity)) : Int32
        n = 0
        each_changing_identity(detail, identities) { n += 1 }
        n
      end

      private def self.each_changing_identity(detail : Store::FlowDetail, identities : Array(Identity), &) : Nil
        return if identities.size < 2
        head = detail.request_head
        base_id = identities.find(&.baseline?) || identities.first
        # A context per identity, dial-less: nothing here goes on a wire, and a `$GEN` value
        # differing between two identities is not what this predicate asks about.
        base = SessionSlot.overlay_head(head, Authorize.resolve_without_report(base_id, Env::Generation.new))
        identities.each do |id|
          next if id.same?(base_id)
          yield if SessionSlot.overlay_head(head, Authorize.resolve_without_report(id, Env::Generation.new)) != base
        end
      end

      # A human sentence for a skip reason, for the readout the tab carries. `:pseudo_header_head`
      # and `:nothing_to_strip` come only from `CacheDeception.skip_reason`; they are worded
      # here, the one home for these.
      REASON_LABELS = {
        no_effect:          "no identity changes them",
        unsafe_method:      "not a safe method to repeat",
        incomplete:         "never completed",
        short_circuited:    "answered by gori",
        gori_originated:    "sent by gori, not the browser",
        out_of_scope:       "outside project scope",
        duplicate:          "already queued",
        missing:            "no flow with that id",
        pseudo_header_head: "stored as an HTTP/2 field list, not a replayable request line",
        not_get:            "not a GET, the one method an object id test sends",
        identity_gone:      "an identity it names no longer exists",
        nothing_to_strip:   "carries no Cookie or Authorization to strip, so the anonymous request is the authenticated one",
      }

      def self.reason_label(reason : Symbol) : String
        REASON_LABELS[reason]? || reason.to_s
      end

      # The dedup key for passive seeding: METHOD + URL, not the flow id.
      #
      # The manual queue dedups by flow id because sending the same capture twice is a
      # re-marking accident. Passive sees a NEW flow every time the browser fetches the page,
      # so a flow-id key would add a row per page load and the queue would be a traffic log.
      # Keying on the endpoint means a session's tenth visit to `/orders` does not requeue it,
      # while `/orders?id=2` — a different resource — still gets its own row.
      def self.key(detail : Store::FlowDetail) : String
        "#{detail.row.method.upcase} #{detail.row.url}"
      end
    end
  end
end
