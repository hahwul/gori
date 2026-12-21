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
      #     target emits on its own is one failed keyed read;
      #   * a request that carries the token is being echoed, which is ordinary reflection and
      #     the planting rule's own finding. That covers the planting request itself;
      #   * a token past the body text this path already reads (`Context::BODY_CAP`, or
      #     `CLIENT_BODY_CAP` for an HTML or JS document) is not seen.
      #
      # Inert without a ledger (`Context#planted` nil): a caller that holds no store.
      class SecondOrderReflection < Rule
        CODE  = "second_order_reflection"
        TITLE = "Stored value reflected in a later response (second-order)"

        # Ledger reads one response may cost, so a page stuffed with token-shaped strings is
        # bounded. Tokens the request carries are dropped before this is counted.
        MAX_LOOKUPS = 16
        # Token occurrences collected from one response before the request is consulted.
        MAX_SEEN = 4096

        def info : RuleInfo
          RuleInfo.new(CODE, "Second-order reflection",
            "Flags a marker an active check sent earlier when it comes back in the response to a request that did not carry it (stored XSS, second-order injection).",
            Category::ACTIVE)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          lookup = ctx.planted || return
          seen = nil.as(Array({Bytes, String})?)
          ctx.detail.response_head.try { |head| seen = collect(head, "header", seen) }
          (ctx.client_body_text || ctx.body_text).try { |text| seen = collect(text.to_slice, "body", seen) }
          return unless found = seen
          sent = request_tokens(ctx.detail)
          found.reject! { |(token, _)| sent.includes?(token) }
          found.uniq! { |(token, _)| token }
          found.first(MAX_LOOKUPS).each do |(token, where)|
            planted = lookup.call(String.new(token)) || next
            acc << Detection.new(CODE, Category::ACTIVE, ctx.host, ctx.url, TITLE,
              Store::Severity::Low, evidence(planted, where), ctx.fid)
          end
        end

        # Slices into `bytes`, so the common response (no token) allocates nothing: 0 B and
        # 2.5-21 µs per body-bearing shape in bench/probe_passive_bench --rules, and 18 µs for
        # its `256 canaries echoed` page, where every token is one the request carries.
        private def collect(bytes : Bytes, where : String,
                            seen : Array({Bytes, String})?) : Array({Bytes, String})?
          Miner::Canary.each_token(bytes) do |at|
            seen ||= [] of {Bytes, String}
            return seen if seen.size >= MAX_SEEN
            seen << {bytes[at, Miner::Canary::LEN], where}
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

        # Both ends of the finding in one comma-free label (`Store.merge_evidence` splits on
        # ", "): where the marker came back, then the insertion point, the check, the host and
        # the flow that planted it. The detection's own flow is the response.
        private def evidence(planted : Store::PlantedToken, where : String) : String
          origin = planted.flow_id.try { |id| " flow ##{id}" } || ""
          "#{planted.token} in #{where}: planted in #{evidence_text(planted.location, 16)} " \
          "#{evidence_text(planted.name, 40)} by #{evidence_text(planted.rule_id, 32)} " \
          "(#{evidence_text(planted.host, 60)}#{origin})"
        end
      end
    end
  end
end
