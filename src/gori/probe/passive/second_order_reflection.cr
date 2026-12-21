require "./rule"
require "../planted"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Passive
      # Second-order reflection (#2273): a marker an active check planted earlier shows up in
      # the response to a request that did not carry it, so the target stored the value and a
      # different request rendered it (stored XSS, second-order injection). Sends nothing.
      #
      # Precision rests on three refusals:
      #   * only a token in the ledger counts (`Probe::Planted`): a token-shaped string the
      #     target emits on its own is one more key in the batched read, and matches nothing;
      #   * a request that carries the token is being echoed, which is ordinary reflection and
      #     the planting rule's own finding. That covers the planting request itself;
      #   * a token past the body text this path already reads (`Context::BODY_CAP`, or
      #     `CLIENT_BODY_CAP` for an HTML or JS document) is not seen.
      #
      # Inert without a ledger (`Context#planted` nil): a caller that holds no store.
      class SecondOrderReflection < Rule
        CODE  = "second_order_reflection"
        TITLE = "Stored value reflected in a later response (second-order)"

        # Distinct tokens collected from one response before the request is consulted. A Miner
        # request carries up to 1024, and its response may echo each of them.
        MAX_SEEN = 4096
        # Distinct tokens the request does not carry, read from the ledger in one batched pass.
        # Far above what a page holds, so token-shaped strings that are not ledger rows (stored
        # Miner canaries) cannot crowd a planted marker out of the read.
        MAX_CANDIDATES = 1024
        # Findings one response raises. Only ledger hits count against it.
        MAX_FINDINGS = 16 # distinct plants, see `evidence`

        NONE = [] of Store::PlantedToken

        def info : RuleInfo
          RuleInfo.new(CODE, "Second-order reflection",
            "Flags a marker an active check sent earlier when it comes back in the response to a request that did not carry it (stored XSS, second-order injection).",
            Category::ACTIVE)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          rows = planted(ctx)
          return if rows.empty?
          rows.map { |row| evidence(row) }.uniq!.first(MAX_FINDINGS).each do |label|
            acc << Detection.new(CODE, Category::ACTIVE, ctx.host, ctx.url, TITLE,
              Store::Severity::Low, label, ctx.fid)
          end
        end

        # The ledger rows whose markers this response renders for a request that did not carry
        # them, oldest plant first. `NONE` is shared: read only.
        def planted(ctx : Context) : Array(Store::PlantedToken)
          lookup = ctx.planted || return NONE
          seen = nil.as(Set(Bytes)?)
          ctx.detail.response_head.try { |head| seen = collect(head, seen) }
          (ctx.client_body_text || ctx.body_text).try { |text| seen = collect(text.to_slice, seen) }
          return NONE unless found = seen
          sent = request_tokens(ctx.detail)
          candidates = [] of String
          found.each do |token|
            next if sent.includes?(token)
            break if candidates.size >= MAX_CANDIDATES
            candidates << String.new(token)
          end
          candidates.empty? ? NONE : lookup.call(candidates)
        end

        # Slices into `bytes`, so the common response (no token) allocates nothing: 0 B and
        # 2.7-21 µs per body-bearing shape in bench/probe_passive_bench --rules. Its two slow
        # shapes: `256 canaries echoed` (every token is one the request carries) is 14 µs, and
        # `500 foreign canaries` read from a ledger at its 20,000-row bound is 112 µs.
        private def collect(bytes : Bytes, seen : Set(Bytes)?) : Set(Bytes)?
          Miner::Canary.each_token(bytes) do |at|
            seen ||= Set(Bytes).new
            return seen if seen.size >= MAX_SEEN
            seen << bytes[at, Miner::Canary::LEN]
          end
          seen
        end

        # Every ledger-shaped token the request holds: head, body, and the body decoded when it
        # is content-encoded.
        private def request_tokens(detail : Store::FlowDetail) : Set(Bytes)
          sent = Set(Bytes).new
          add = ->(bytes : Bytes) { Miner::Canary.each_token(bytes) { |at| sent << bytes[at, Miner::Canary::LEN] } }
          add.call(detail.request_head)
          if body = detail.request_body
            add.call(body)
            decoded, _ = Proxy::Codec::ContentDecode.decode(detail.request_head, body, Context::BODY_CAP)
            decoded.try { |bytes| add.call(bytes) }
          end
          sent
        end

        # The plant, as the operator acts on it: the insertion point, the check, and the host
        # and flow the probe was built from. The per-send token is left out on purpose, so
        # every re-probe of one parameter from one flow is the SAME label and a grouped
        # finding's `PROBE_EVIDENCE_CAP` is spent on distinct plants, not on sends. Comma-free
        # (`Store.merge_evidence` splits on ", "). The detection's own flow is the response.
        private def evidence(planted : Store::PlantedToken) : String
          origin = planted.flow_id.try { |id| " flow ##{id}" } || ""
          "#{evidence_text(planted.location, 16)} #{evidence_text(planted.name, 40)} planted by " \
          "#{evidence_text(planted.rule_id, 32)} (#{evidence_text(planted.host, 60)}#{origin})"
        end
      end
    end
  end
end
