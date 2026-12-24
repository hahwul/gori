require "./issue"
require "../store"
require "../oast"

module Gori
  module Probe
    # The out-of-band half of the active scanner: the seam between a rule that plants an OAST
    # payload and the callback that proves the target used it.
    #
    # Every other active rule closes its own loop — it writes a request and reads the answer on
    # the same socket. A blind vulnerability has no answer on that socket by definition: the
    # evidence is a DNS/HTTP request the TARGET makes to a third-party interaction server,
    # arriving seconds to hours later through a channel gori is not a party to. So the check is
    # split in two, and neither half knows about the other except through this module:
    #
    #   * PLANT (`Minter`) — at plan time a rule asks for a payload. Minting is a LOCAL call
    #     (`Oast::Provider#generate_payload` is network-free by invariant), so a rule stays a
    #     pure function of (flow, opts) and the planning path keeps costing no sockets. The rule
    #     attaches a `Candidate` to its Plan saying what finding this payload would prove.
    #   * PROMOTE (`.sweep`) — later, a callback carrying that payload's token lands in
    #     `oast_callbacks` (written by whichever surface is polling: the TUI's OAST listener,
    #     `gori run oast`, the MCP tools). The sweep matches it to the stored probe and emits
    #     the Detection.
    #
    # Nothing is emitted on the plant alone. A payload going out is not a finding — the whole
    # value of an out-of-band check is that the target either called home or it didn't — so an
    # unmatched row stays unmatched and says nothing.
    #
    # Named OutOfBand rather than Oast because `Gori::Probe::Oast` would put an `Oast` constant
    # inside `Gori::Probe`, where every existing `Oast::` reference resolves lexically and would
    # silently start pointing at this module instead of the engine.
    module OutOfBand
      # Shortest token the sweep will trust to attribute a callback. Every provider's nonce is
      # at least 8 chars (postbin's is exactly 8); a shorter one is a mis-mint, not a real token.
      TOKEN_MIN = 6

      # What a rule attaches to its Plan: the payload it planted and the finding a callback for
      # that payload would prove. `token` is the provider-minted nonce (see
      # `Oast::Provider#payload_token`) and is the ONLY thing tying a later callback to this
      # request, so it is stored as the row's unique key.
      record Candidate,
        token : String,
        payload : String,
        session_id : Int64,
        code : String,
        title : String,
        severity : Store::Severity,
        evidence : String? = nil,
        category : String = Category::ACTIVE

      # Hands a rule a fresh payload. Abstract so a spec can drive an OAST rule with a
      # deterministic payload and no oast_sessions row at all.
      abstract class Minter
        # A fresh payload, or nil when this minter can no longer produce one. Never raises:
        # a rule calls it on the planning path, where an exception would take the rule out.
        abstract def mint : {String, String, Int64}?
      end

      # The real minter: mints from a registered `oast_sessions` row.
      #
      # It reads the session ONCE, at build time, and rebuilds its `Oast::Provider` from the
      # stored row — every provider persists its own normalized base URL as `server_url`, so the
      # session alone reconstructs a provider that mints the same payload shape the live
      # listener does. No provider CONFIG lookup, and so no dependence on the config still
      # existing: a session outlives the provider row it was registered through (the operator
      # can delete or re-scope the provider), and a probe minted against a live server should
      # not stop working because the bookkeeping around it moved.
      class StoreMinter < Minter
        getter session_id : Int64

        # nil when this project has no OAST session to mint from — the ordinary state, and the
        # reason every OAST rule plans nothing rather than erroring. The most-recently-POLLED
        # session wins (see pick_session): sessions accumulate across a project's life, and the one
        # a listener is actively polling is where a callback will be read — not necessarily the
        # newest row, which may have been registered and then stopped.
        #
        # The row is DATA, not an instruction: it may have arrived in a shared project archive,
        # and what it holds is spliced into requests sent to the operator's target. So a row whose
        # correlation id or server URL fails the provider's own register-time check
        # (`Provider.correlation_id_ok?` / `server_url_ok?`) is never minted from.
        def self.build(store : Store) : StoreMinter?
          rec = pick_session(store.oast_sessions)
          return nil unless rec
          return nil unless Oast::Provider.correlation_id_ok?(rec.correlation_id) &&
                            Oast::Provider.server_url_ok?(rec.server_url)
          kind = Oast::ProviderKind.parse?(rec.kind)
          return nil unless kind
          provider = Oast::Provider.build(kind, rec.server_url, rec.token)
          session = Oast::Session.new(rec.id, kind, rec.server_url, rec.correlation_id,
            rec.secret, private_key_pem: rec.private_key_pem, token: rec.token, registered: true)
          new(provider, session)
        rescue DB::Error | SQLite3::Exception
          nil
        end

        # The session a fresh payload should mint against: the one something is actually polling.
        # A live TUI listener heartbeats `last_poll_at` every cycle, so the most-recently-polled
        # session is the live one — not necessarily the newest row, which may have been registered
        # and then stopped (its correlation id dead, a payload minted against it never calling
        # home). Among equals the newest id wins.
        #
        # A session never polled (null `last_poll_at`) is not a candidate at all. Every register
        # path stamps its row the moment it is saved (TUI, `gori run oast`, MCP `oast_start`) and
        # every resume stamps it again, so a session gori itself set up is never in that state;
        # what is, is a row an imported archive brought in (`ProjectArchive` nulls the stamp) or one
        # from before heartbeating. Neither has a listener in THIS install, so a payload minted
        # against it would call home to someone the operator never chose — and a stamp copied from
        # the archive must not outrank the operator's own listener. A resume makes it a candidate.
        private def self.pick_session(sessions : Array(Store::OastSessionRecord)) : Store::OastSessionRecord?
          sessions.select(&.last_poll_at).max_by? { |s| {s.last_poll_at || Int64::MIN, s.id} }
        end

        def initialize(@provider : Oast::Provider, @session : Oast::Session)
          @session_id = @session.id
        end

        def mint : {String, String, Int64}?
          payload = @provider.generate_payload(@session)
          token = @provider.payload_token(payload)
          return nil if token.empty?
          {payload, token, @session_id}
        rescue
          nil
        end
      end

      # Whether an out-of-band rule could plant anything in this project — i.e. whether a scan
      # would be handed a minter at all. A surface that lists an OOB rule as ENABLED needs this
      # to be able to say when the rule is nonetheless inert: with no session it plans nothing
      # and sends nothing, so an empty active result reads as "no blind (out-of-band) vulnerability"
      # when what it means is "never looked". The TUI's Rules sub-tab already badges that state
      # ("needs OAST"); this is the same question asked from a headless surface.
      #
      # Deliberately `StoreMinter.build` rather than a bare `oast_sessions.empty?`: a row whose
      # kind no longer parses, or that cannot be rebuilt into a provider, is not a session a
      # payload can be minted against either — and a notice that disagreed with the scan it
      # describes would be worse than no notice.
      def self.available?(store : Store) : Bool
        !StoreMinter.build(store).nil?
      end

      # Persist one outstanding probe. THE writer — the TUI analyzer and the headless scan both
      # come through here, so the two cannot drift on what a plant records (they are separate
      # send loops that look like one, which is exactly how the verbatim-marking defect this
      # module sits next to survived for months).
      #
      # `flow_id` is passed rather than read off `row`, because a Repeater-sourced detail has a
      # synthetic row id that is not a flow. Store failures are swallowed: an unrecordable probe
      # costs one missed finding, while raising would report the whole probe as errored.
      def self.record(store : Store, rule_id : String, c : Candidate, row : Store::FlowRow,
                      flow_id : Int64?) : Nil
        store.insert_probe_oast_probe(c.token, c.payload, c.session_id, rule_id, c.code,
          c.category, c.title, c.severity, row.host, row.url, c.evidence,
          (flow_id && flow_id > 0) ? flow_id : nil)
      rescue DB::Error | SQLite3::Exception
      end

      # Fold every OAST callback newer than `since_id` against this project's outstanding
      # probes, promoting each match to a Detection. Returns {detections, new watermark}.
      #
      # The watermark is the caller's, not the store's, and starting from 0 is correct on a cold
      # start: callbacks and probes both persist, so a payload planted in one run and answered
      # while gori was closed is matched on the next sweep. After that first full pass the
      # watermark makes each tick read only what arrived since.
      #
      # `Store#promote_probe_oast` is what makes a promotion happen exactly once — a conditional
      # UPDATE, so two surfaces sweeping the same project (the TUI's timer and a headless
      # `gori run probe`) cannot both emit the issue — and it WRITES the issue in that same
      # transaction. What this returns is therefore already persisted: a caller reports it and
      # never upserts it again. A rolled-back promotion returns nothing and keeps `since_id`, so
      # the next sweep re-reads the same callbacks against probes that are still pending.
      def self.sweep(store : Store, since_id : Int64) : {Array(Detection), Int64}
        # Read before the probes: a callback filed after them may answer one they do not list,
        # so it is left for the next sweep.
        newest = store.newest_oast_callback_id
        return {[] of Detection, since_id} if newest <= since_id
        pending = store.probe_oast_pending
        return {[] of Detection, newest} if pending.empty?
        matches = [] of {Int64, String, Detection}
        tokens = TokenIndex.new(pending)
        each_callback(store, since_id, newest) do |cb|
          {cb.full_id.to_slice, cb.raw_request}.each do |bytes|
            tokens.take(bytes) { |p| matches << {p.id, p.token, detection_for(p, cb)} }
          end
        end
        promoted = store.promote_probe_oast(matches)
        promoted ? {promoted, newest} : {[] of Detection, since_id}
      end

      # Callbacks read at a time. A cold sweep faces every one the project ever caught, each up
      # to a poll's 16 MiB a side.
      SWEEP_PAGE = 16

      private def self.each_callback(store : Store, since_id : Int64, upto_id : Int64,
                                     & : Store::OastCallbackRecord ->) : Nil
        while since_id < upto_id
          page = store.oast_callbacks_since(since_id, SWEEP_PAGE)
          return if page.empty?
          page.each do |cb|
            return if cb.id > upto_id
            yield cb
            since_id = cb.id
          end
          TimeSlice.tick(1, after: 0)
        end
      end

      # The outstanding tokens, found in one pass over a callback however many are pending. The
      # callback's bytes are whatever the far side sent, up to a poll's 16 MiB, and a scan per
      # probe held the process for as long as the two multiplied.
      #
      # Compared without ASCII case. The token is already lower-case (payload_token guarantees it)
      # and the callback may not be: DNS 0x20 case randomization means the resolver echoes the
      # payload host back in mixed case, and a byte-exact comparison would miss the one protocol
      # an out-of-band check most often lands on.
      private class TokenIndex
        TAIL_MASK   = (1_u64 << (TOKEN_MIN * 8)) - 1
        YIELD_BYTES = 256 * 1024

        # Keyed by the last TOKEN_MIN bytes: an interactsh token opens with the session's
        # correlation id, so its head is the one part every pending token shares.
        @by_tail = {} of UInt64 => Array(Store::ProbeOastRecord)
        # Whether any token ends in these two bytes, asked before the hash is.
        @ends = Bytes.new(0x10000)

        def initialize(pending : Array(Store::ProbeOastRecord))
          pending.each do |p|
            # A token is a unique-per-mint nonce, so the only callback that carries it is the one
            # this probe drew. Guard against a pathologically short token (a mis-minted or truncated
            # value) matching arbitrary callback bytes by coincidence: every real provider mints ≥ 8
            # chars, so anything shorter is not a token we should trust to attribute a finding.
            next if p.token.bytesize < TOKEN_MIN
            tail = p.token.to_slice[-TOKEN_MIN..].reduce(0_u64) { |acc, b| (acc << 8) | b }
            (@by_tail[tail] ||= [] of Store::ProbeOastRecord) << p
            @ends[tail & 0xffff] = 1_u8
          end
        end

        # Every probe whose token is in `bytes`, each yielded once and then forgotten.
        def take(bytes : Bytes, & : Store::ProbeOastRecord ->) : Nil
          tail = 0_u64
          bytes.each_with_index do |b, i|
            Fiber.yield if i % YIELD_BYTES == YIELD_BYTES - 1
            tail = ((tail << 8) | lower(b)) & TAIL_MASK
            next if @ends[tail & 0xffff] == 0 || i + 1 < TOKEN_MIN
            next unless probes = @by_tail[tail]?
            next unless probes.any? { |p| ends_at?(bytes, i + 1, p.token.to_slice) }
            found, rest = probes.partition { |p| ends_at?(bytes, i + 1, p.token.to_slice) }
            @by_tail[tail] = rest
            found.each { |p| yield p }
          end
        end

        private def ends_at?(bytes : Bytes, stop : Int32, token : Bytes) : Bool
          start = stop - token.size
          return false if start < 0
          token.each_with_index { |b, i| return false unless lower(bytes[start + i]) == b }
          true
        end

        private def lower(b : UInt8) : UInt8
          0x41_u8 <= b <= 0x5a_u8 ? b | 0x20_u8 : b
        end
      end

      # The promoted finding. Evidence names the protocol and the source the callback came
      # from, appended to whatever the rule recorded at plant time (the parameter it used), so
      # the issue reads as the full round trip rather than as either half of it.
      private def self.detection_for(p : Store::ProbeOastRecord,
                                     cb : Store::OastCallbackRecord) : Detection
        hit = "#{cb.protocol.upcase} callback from #{cb.source_ip || "an unknown source"}"
        evidence = (ev = p.evidence) ? "#{ev} → #{hit}" : hit
        Detection.new(p.code, p.category, p.host, p.url, p.title, p.severity,
          evidence: evidence, flow_id: p.flow_id)
      end
    end
  end
end
