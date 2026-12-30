require "json"
require "../../utf8"
require "./types"
require "./graphql_introspection"
require "./cross_site"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # GraphQL array batching: one HTTP request that carries several operations. A server that
      # accepts it lets a client run many login or OTP mutations under one request, so a rate
      # limit counted per request (at the edge or in middleware) stops counting attempts. That is
      # the whole finding; whether a limit exists, and what it counts, is for the operator to
      # check, so this is Low.
      #
      # It inherits `graphql_introspection_active`'s posture, the deliberate SAFE_METHODS
      # exception argued there: the same endpoint predicate, the captured body NEVER replayed,
      # and a fixed side-effect-free body sent with the captured method. Here that body is a JSON
      # array of two `{<alias>:__typename}` queries, each alias a fresh canary.
      #
      # POST only. An array batch has no GET spelling: GraphQL over HTTP puts one operation in
      # `?query=`, and the servers that batch (Apollo, graphql-java's batching, Hot Chocolate)
      # read the array from a POST body. A captured GET endpoint plans nothing.
      #
      # Fires only on a 2xx whose body is a JSON array of exactly two objects, the first holding
      # its own alias and nothing else under `data` and the second likewise. An error object, a single result, an array
      # of errors and an echo of the request (the aliases present, but not as `data` keys) refuse.
      class GraphqlBatching < Rule
        def info : RuleInfo
          RuleInfo.new("graphql_batching", "GraphQL array batching (active)",
            "Sends two __typename queries as one JSON array to a GraphQL POST endpoint and flags a " \
            "server that answers each in its own result.",
            Category::INFOLEAK)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail).try { |path| endpoint_key(detail, "POST", path, tag: CrossSite.signed_in?(detail) ? "user" : nil) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          path = gate(detail) || return nil
          a, b = GraphqlBatching.alias_canary, GraphqlBatching.alias_canary
          body = %([{"query":"{#{a}:__typename}"},{"query":"{#{b}:__typename}"}])
          Plan.new(GraphqlIntrospection.post(detail.request_head, path, body),
            [Param.new("body", path, a), Param.new("body", path, b)], endpoint_key(detail, "POST", path, tag: CrossSite.signed_in?(detail) ? "user" : nil))
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless result.ok? && (200..299).includes?(probe_status(result))
          aliases = plan.params.map(&.canary)
          return [] of Detection unless GraphqlBatching.batched?(decoded_text(result), aliases)
          path = plan.params.first.name
          [Detection.new("graphql_batching", Category::INFOLEAK, detail.row.host, detail.row.url,
            "GraphQL array batching accepted", Store::Severity::Low, path[0, 120], detail.row.id)]
        rescue
          [] of Detection
        end

        # A JSON array of exactly `aliases.size` objects, element i answering only alias i under `data`.
        def self.batched?(text : String, aliases : Array(String)) : Bool
          results = JSON.parse(text).as_a? || return false
          return false unless results.size == aliases.size
          results.each_with_index.all? do |r, i|
            data = r.as_h?.try(&.["data"]?).try(&.as_h?)
            !data.nil? && data.keys == [aliases[i]]
          end
        rescue JSON::ParseException
          false
        end

        # A GraphQL name (`[_A-Za-z][_0-9A-Za-z]*`) no schema or server message would hold.
        def self.alias_canary : String
          "g#{Random::Secure.hex(6)}"
        end

        # The path of a well-formed POST to a GraphQL endpoint, else nil.
        private def gate(detail : Store::FlowDetail) : String?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed || method.upcase != "POST"
          return nil unless GraphqlIntrospection.endpoint?(detail, target)
          path_only(Active.origin_form(target))
        end
      end
    end
  end
end
