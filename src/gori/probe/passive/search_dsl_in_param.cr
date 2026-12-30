require "json"
require "../../raw_json"
require "./rule"
require "./sent"

module Gori
  module Probe
    module Passive
      # A search or a database query that the client writes whole: Elasticsearch's query language
      # (`{"query":{"bool":{"must":[…]}}}`, `_msearch` through a proxy) or MongoDB's
      # (`{"pipeline":[{"$match":…}]}`, `{"where":{"$or":[…]}}`). The caller drops the clause that hides
      # other people's records, asks another index, or joins another collection. Low.
      #
      # `sql_in_param` is the same for SQL and `orm_filter_param` for single operators. Services made to be
      # asked like this by a browser (Algolia, Typesense, Firestore, MongoDB's Data API), Kibana and a Parse
      # server are left out.
      class SearchDslInParam < Rule
        def info : RuleInfo
          RuleInfo.new("search_dsl_in_param", "Search or database query written by the client",
            "Flags an Elasticsearch query, a MongoDB pipeline or a MongoDB condition in a request.",
            Category::INFOLEAK)
        end

        CLAUSES = Set{"bool", "match", "match_all", "match_phrase", "match_phrase_prefix", "multi_match", "term", "terms", "range", "wildcard",
                      "query_string", "simple_query_string", "nested", "function_score", "exists", "prefix", "regexp", "fuzzy", "script_score",
                      "constant_score", "dis_max", "has_child", "has_parent", "ids", "more_like_this", "knn", "match_bool_prefix"}
        # What an aggregation is made of.
        BUCKETS = Set{"terms", "avg", "sum", "min", "max", "cardinality", "date_histogram", "histogram", "range", "filter", "filters", "nested", "stats", "top_hits", "percentiles", "composite"}
        # What only a `bool` of Elasticsearch holds.
        OCCURS = Set{"must", "must_not", "should", "filter"}
        STAGES = Set{"$match", "$group", "$project", "$lookup", "$unwind", "$facet", "$addFields", "$sort", "$limit", "$skip", "$count", "$unionWith", "$sample", "$set",
                     "$geoNear", "$search", "$vectorSearch", "$replaceRoot", "$replaceWith", "$bucket", "$bucketAuto", "$graphLookup", "$sortByCount", "$redact", "$out", "$merge"}
        # A stage that no list of something else has.
        MAIN_STAGES = Set{"$match", "$group", "$project", "$lookup", "$unwind", "$facet", "$unionWith", "$geoNear", "$search", "$vectorSearch", "$replaceRoot",
                          "$bucket", "$graphLookup", "$sortByCount"}
        LOGIC      = Set{"$or", "$and", "$nor", "$expr", "$where", "$elemMatch"}
        CONDITIONS = Set{"filter", "filters", "where", "query", "q", "conditions", "condition", "criteria", "match", "selector", "find"}

        BY_DESIGN = {"algolia.net", "algolianet.com", "algolia.io", "typesense.net", "googleapis.com", "mongodb-api.com", "mongodb.com", "searchbase.io", "meilisearch.io", "elastic.co", "found.io"}

        class_getter gate : Regex { Utf8.tolerant(/(?:"|%22)(?:bool|(?:multi_)?match(?:_all|_phrase(?:_prefix)?|_bool_prefix)?|aggs|aggregations|ids|more_like_this|knn|terms?|range|wildcard|(?:simple_)?query_string|nested|function_score|exists|prefix|regexp|fuzzy|script_score|constant_score|dis_max|\\?(?:\$|%24)(?:match|group|project|lookup|unwind|facet|unionWith|geoNear|search|vectorSearch|replaceRoot|bucket|graphLookup|sortByCount|or|and|nor|expr|where|elemMatch))\\?(?:"|%22)\s{0,4}(?::|%3a)/i) }

        MAX_DEPTH =    10
        MAX_NODES = 4_000
        MAX_LINES =     4

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (app = ctx.app) && Sent.taken?(app)
          return unless (text = app.input_text) && SearchDslInParam.gate.matches?(text)
          return if by_design?(app) || text.includes?(%("_ApplicationId")) || (Sent.report?(app) && !Sent.event_path.matches?(Sent.path(app)))
          return unless found = body(app) || values(app)
          acc << Detection.new("search_dsl_in_param", Category::INFOLEAK, ctx.host, ctx.url,
            "Client writes a whole search or database query", Store::Severity::Low, evidence_text(found, 120), ctx.fid)
        end

        private def by_design?(app : Context) : Bool
          host = app.host.downcase
          return true if BY_DESIGN.any? { |name| host.ends_with?(name) }
          app.req.headers.any? { |header| Utf8.subject(header.name).matches?(/\A(?:kbn-|osd-|x-grafana-|x-parse-application-id|x-algolia-|x-typesense-)/i) }
        end

        private def body(app : Context) : String?
          type = app.req.headers.get?("Content-Type")
          return if MediaType.multipart?(type) || MediaType.form_urlencoded?(type)
          return unless (text = app.request_body_text) && text.starts_with?(/\s{0,8}[{\[]/)
          query(text) || (text.each_line.first(MAX_LINES).each { |line| query(line).try { |found| return found } } if text.includes?('\n'))
        end

        # `?q={"query":…}`, and a query that stands in a string of the JSON.
        private def values(app : Context) : String?
          app.inputs.each do |input|
            next unless input.value.starts_with?(/\s{0,8}[{\[]/)
            query(input.value, input.name).try { |found| return "#{input.name} (#{input.where}): #{found}" }
          end
        end

        private def query(text : String, under : String? = nil) : String?
          return unless text.bytesize <= Context::BODY_CAP && SearchDslInParam.gate.matches?(text)
          walk(Gori::RawJson.parse(text), under, 0, [MAX_NODES])
        rescue JSON::ParseException
        end

        private def walk(node : JSON::Any, under : String?, depth : Int32, left : Array(Int32)) : String?
          return if depth > MAX_DEPTH || (left[0] -= 1) <= 0
          if object = node.as_h?
            found = elastic(object, under) || condition(object, under)
            return found if found
            object.each do |key, value|
              walk(value, key, depth + 1, left).try { |inner| return inner }
            end
          elsif list = node.as_a?
            return "MongoDB pipeline (#{stages(list).join(" ")})" if pipeline?(list)
            list.each { |item| walk(item, under, depth + 1, left).try { |inner| return inner } }
          end
        end

        private def elastic(object : Hash(String, JSON::Any), under : String?) : String?
          if bool = object["bool"]?.try(&.as_h?)
            return "Elasticsearch query (bool)" if bool.any? { |key, value| OCCURS.includes?(key) && (value.as_a? || value.as_h?) }
          end
          if aggregated?(object["aggs"]? || object["aggregations"]?)
            return "Elasticsearch query (aggs)"
          end
          return unless under == "query" && object.size == 1
          clause, value = object.first
          return unless CLAUSES.includes?(clause) && (inner = value.as_h?)
          "Elasticsearch query (#{clause})" if shaped?(clause, inner)
        end

        # An application's own `term` or `match` is not shaped like a clause.
        private def shaped?(clause : String, inner : Hash(String, JSON::Any)) : Bool
          case clause
          when "range"  then inner.values.all? { |value| value.as_h?.try(&.each_key.any?(&.in?("gt", "gte", "lt", "lte"))) }
          when "ids"    then !inner["values"]?.nil?
          when "exists" then !inner["field"]?.nil?
          when "nested" then !inner["path"]?.nil?
          when "terms"  then inner.values.any? { |value| value.as_a? || value.as_h? }
          when "term", "match", "match_phrase", "match_phrase_prefix", "match_bool_prefix", "prefix", "wildcard", "fuzzy", "regexp"
            inner.keys.count { |key| !key.in?("boost", "_name") } == 1
          else true
          end
        end

        private def aggregated?(node : JSON::Any?) : Bool
          node.try(&.as_h?).try(&.any? { |_, value| value.as_h?.try { |agg| agg.any? { |key, inner| BUCKETS.includes?(key) && inner.as_h? } && agg.each_key.all? { |key| BUCKETS.includes?(key) || key.in?("aggs", "aggregations", "meta") } } }) || false
        end

        private def condition(object : Hash(String, JSON::Any), under : String?) : String?
          return unless under && CONDITIONS.includes?(under.downcase)
          operator = object.each_key.find { |key| LOGIC.includes?(key) } || return
          "MongoDB condition (#{operator})"
        end

        private def pipeline?(list : Array(JSON::Any)) : Bool
          return false if list.empty? || list.size > 64
          names = stages(list)
          names.size == list.size && names.any? { |name| MAIN_STAGES.includes?(name) }
        end

        private def stages(list : Array(JSON::Any)) : Array(String)
          list.compact_map { |item| item.as_h?.try { |stage| stage.first_key if stage.size == 1 && STAGES.includes?(stage.first_key) } }
        end
      end
    end
  end
end
