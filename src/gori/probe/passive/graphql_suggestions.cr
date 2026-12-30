require "./rule"
require "../../graphql"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # A GraphQL validation error that suggests real field, argument or type names (category
      # "infoleak"). graphql-js and the servers built on it answer `{ nam }` with
      # `Cannot query field "nam" on type "User". Did you mean "name"?`. Disabling introspection
      # does not turn this off, so a schema that introspection hides can still be recovered one
      # guess at a time (Clairvoyance automates it). The finding is "the schema is not actually
      # hidden"; `graphql_introspection` is the case where it was never hidden at all.
      #
      # Three signals, all required:
      #   * the request is a GraphQL operation, as `Gori::Graphql` parses it;
      #   * the response is JSON with an `"errors"` array;
      #   * an error message carries the graphql-js validation wording (`Cannot query field`,
      #     `Unknown argument`, `Unknown type`, or an input object's field, enum value or variable) followed in the same JSON string by `Did you mean`.
      #
      # Refused look-alikes: a search API's `"suggestion": "Did you mean \"shoes\"?"` (no errors
      # array, not a GraphQL request), a REST validator saying `Unknown parameter … Did you mean`
      # (wrong wording, not GraphQL), and a GraphQL error with no suggestion in it.
      class GraphqlSuggestions < Rule
        def info : RuleInfo
          RuleInfo.new("graphql_suggestions", "GraphQL field suggestions",
            "Flags GraphQL errors that suggest valid field, argument or type names (\"Did you mean …\"), which recover the schema even with introspection disabled.",
            Category::INFOLEAK)
        end

        # Literal prefilter: a clean body is skipped by one memchr-driven pass.
        class_getter needle : Regex { Utf8.tolerant(/Did you mean /) }

        # The suggestion inside one error's `message` string: the graphql-js wording or that of a
        # server that words it itself (async-graphql, graphql-core, graphql-ruby), then up to
        # 400 bytes of the same string (escaped quotes included), then the suggestion. Keyed on
        # `"message"` so the same sentence in a data field (an issue title quoting the error)
        # beside an unrelated error is not read as the server's own. `Did you mean "user { ... }"?` only repeats
        # the query.
        class_getter suggestion : Regex do
          Utf8.tolerant(/"message"\s*:\s*"(?:(?:Cannot query field|Unknown argument|Unknown type|Unknown field|No such type) |(?:Field|Value|Variable|Argument|Enum|InputObject) (?:\\"|'|\\u0027))(?:[^"\\]|\\.){0,400}?Did you mean (?!(?:\\"|'|\\u0027)\w{1,100}+ \{ )/)
        end

        class_getter errors : Regex { Utf8.tolerant(/"errors"\s*:\s*\[/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response
          ct = ctx.content_type
          return unless ct.nil? || Gori::MediaType.graphql_document?(ct) || ctx.json_answer?
          return unless (text = ctx.body_text) && GraphqlSuggestions.needle.matches?(text)
          return unless GraphqlSuggestions.suggestion.matches?(text) && GraphqlSuggestions.errors.matches?(text)
          return unless Graphql.from_flow(ctx.req.target, ctx.detail.request_head, ctx.detail.request_body)
          acc << Detection.new("graphql_field_suggestions", Category::INFOLEAK, ctx.host, ctx.url,
            "GraphQL errors suggest schema names", Store::Severity::Low,
            "\"Did you mean\" in a GraphQL validation error", ctx.fid)
        end
      end
    end
  end
end
