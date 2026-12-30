require "json"
require "uri"
require "./rule"
require "../../media_type"
require "../../raw_json"

module Gori
  module Probe
    module Passive
      # A request whose parameter names the OPERATOR of a database filter, not only a value (category
      # "infoleak"): `username__startswith=a` (Django, Beego, Tortoise), `q[email_cont]=` (Ransack),
      # `filters[email][$contains]=` (Strapi, Directus, Payload), `resetToken[not]=x` and
      # `{"where":{"email":{"startsWith":"a"}}}` (Prisma), `{"password":{"$regex":"^a"}}` (MongoDB). A
      # server that hands these to its ORM lets the client pick the column as well, so
      # `password__startswith=a` answers a question about a column the API never returns, one character at
      # a time (an "ORM leak").
      #
      # Medium when the column is itself a secret, whatever the operator. Low for any other, and then only
      # for an operator that reads part of a value: `created_at__gte` and `price[lt]` are ordinary
      # filters. A documented search API is such a request too, and is one to review and dismiss.
      #
      # Left out: OData's `$filter` and GraphQL's `where`, whose schema says what may be asked; a request
      # that the server turned down; and an operator under a plain name (`reactions[like]=1`) with nothing
      # around it that says filter. Evidence is the parameter's name, never its value.
      class OrmFilterParam < Rule
        def info : RuleInfo
          RuleInfo.new("orm_filter_param", "ORM filter operator in request parameter",
            "Flags a query, form or JSON parameter that names a database filter operator (username__startswith, q[email_cont], filters[email][$contains]), through which hidden columns can be read.",
            Category::INFOLEAK)
        end

        # Operators that compare with part of a value, with a `_` where a spelling may have one.
        PARTIAL_WORDS = %w[contains icontains contains_i ncontains nicontains not_contains not_contains_i does_not_contain
          starts_with istarts_with starts_with_i nstarts_with nistarts_with not_starts_with
          ends_with iends_with ends_with_i nends_with niends_with not_ends_with
          like ilike nlike nilike not_like not_ilike regex iregex regexp iregexp not_regexp]
        # Operators that compare with the whole of it.
        WHOLE_WORDS = %w[not ne neq nei not_eq not_equals eq eqi equals exact iexact gt gte lt lte greater_than greater_than_equal
          less_than less_than_equal in nin not_in is_null null nnull not_null exists empty nempty between nbetween range search]
        PARTIAL = PARTIAL_WORDS.map(&.delete('_')).to_set
        WHOLE   = WHOLE_WORDS.map(&.delete('_')).to_set
        # In JSON these are words of schemas and validation rules as well (`"in":"header"`).
        PLAIN = Set{"in", "regex", "regexp", "equals", "eq", "like", "range", "search", "exists", "empty", "null"}
        # What may stand beside an operator.
        BESIDE = Set{"mode", "options", "casesensitive"}
        SCHEMA = Set{"messages", "errors", "rules", "schema", "validation", "validations", "properties", "components", "definitions"}
        # Django has no other spelling than these.
        DJANGO = Set{"contains", "icontains", "startswith", "istartswith", "endswith", "iendswith", "regex", "iregex",
                     "exact", "iexact", "gt", "gte", "lt", "lte", "in", "isnull", "range"}
        # What a filter hangs under.
        ROOTS = Set{"where", "filter", "filters", "q", "query", "search", "criteria", "conditions", "selector"}
        # What stands beside the query of a GraphQL request.
        GRAPHQL = {"variables", "operationName", "extensions"}
        # Joins two filters and names no column.
        LOGIC = Set{"and", "or", "not", "nor", "some", "every", "none", "is", "elemmatch"}

        # A column that no API should answer a question about. A bare `token` is a coin on half the sites
        # that filter by one, and `salt` is on food.
        class_getter secret : Regex do
          /passw(?:or)?d|(?:\A|_)pwd|passphrase|passcode|(?:reset|recovery?|access|refresh|auth|api|session|remember|invit[a-z]{1,5}|verif[a-z]{1,8}|confirm[a-z]{0,5}|activation|magic|login)_?token|(?<!top_)(?<!top)secret(?!ar|_?santa)|(?:\A|_)t?otp(?:\z|_)|(?:api|private)_?key|credentials?_|(?:\A|_)ssn\z/i
        end

        # A column that is only about one: when it changed, how long it is, whether there is one.
        class_getter about : Regex { /\A(?:has|is|needs?|uses?|shows?)(?:_|[A-Z])|(?:_at|At|_id|Id|(?i:(?<!js)on|(?<!mess)age|date|time|expir\w*|enabled|required|changed|updated|modified|requested|last_?set|last_?used|count|status|type|name|hint|policy|less|length|strength|attempts?|level|sent|protected|permissions?|options?))\z/ }

        def self.secret?(column : String) : Bool
          secret.matches?(column) && !about.matches?(column)
        end

        # `q[email_or_name_cont_any]`: Ransack's predicates and ActiveAdmin's, behind the column.
        class_getter ransack : Regex { /\Aq\[([a-z]\w{0,120}?)_(?:(?:not_|does_not_|i_)?(cont|matches|(?<=does_not_)match|contains|starts_with|ends_with)|(?:not_)?(start|end)|(not_eq|eq|gteq|gt|lteq|lt|in|not_in|null|not_null|present|blank|equals))(?:_any|_all)?\](?:\[\])?\z/ }
        # `q[created_at_start]=2026-01-01` is where a period begins, `q[phone_start]=010` how a number does.
        class_getter text : Regex { /\A[^\d]*[A-Za-z]/ }
        class_getter text_column : Regex { /(?:\A|_)(?:phone|mobile|tel|e?mail|(?:user_?|nick_?)?name|zip(?:_?code)?|address)\z/i }

        # Any of the operators as a JSON key, Django's behind a column, and Ransack's `q`. Most bodies hold none.
        class_getter json_operator : Regex do
          words = (PARTIAL_WORDS + WHOLE_WORDS).map(&.gsub("_", "_?")).join('|')
          Utf8.tolerant(/"(?=[$_]?[NnIiCcSsEeLlRrGgDdBb])[$_]?(?:#{words})"\s*+:/i)
        end
        class_getter json_lookup : Regex { Utf8.tolerant(/__[a-z]{2,11}"\s*+:|"q"\s*+:\s*+\{/) }

        MAX_PAIRS = 256
        # A longer body is data to store, not a question.
        MAX_JSON  = 16 * 1024
        MAX_NAME  =   200
        MAX_DEPTH =    12
        MAX_KEYS  = 5_000
        MAX_NAMES =     3
        MAX_FOUND =    64

        # A filter: what it is called in the request, and whether its column is a secret.
        record Filter, name : String, secret : Bool

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status) && (app = ctx.app)
          found = [] of Filter
          pairs(app.query_pairs, found)
          body(app, found)
          return if found.empty?
          secrets, others = found.uniq(&.name).partition(&.secret)
          names = secrets.empty? ? others : secrets
          acc << Detection.new("orm_filter_param", Category::INFOLEAK, ctx.host, ctx.url,
            secrets.empty? ? "Client chooses the filter operator of a database query" : "Client can filter by a secret column",
            secrets.empty? ? Store::Severity::Low : Store::Severity::Medium,
            names.first(MAX_NAMES).map { |f| evidence_text(shown(f.name)) }.uniq!.join(", "), ctx.fid)
        end

        # The end of a long name: the column and the operator stand there.
        private def shown(name : String) : String
          return name if name.size <= 64
          tail = name[-60..]
          "…#{tail[(tail.index(/[\[.]|__/) || 0)..]}"
        end

        private def body(ctx : Context, found : Array(Filter)) : Nil
          return if (raw = ctx.detail.request_body).nil? || raw.empty?
          type = ctx.req.headers.get?("Content-Type") || return
          if Gori::MediaType.json_document?(type)
            ctx.request_body_text.try { |text| json(text, found) }
          elsif Gori::MediaType.essence(type) == "application/x-www-form-urlencoded"
            text = ctx.request_body_text || return
            return unless text.includes?("__") || text.includes?('[') || text.includes?("%5") || text.includes?("%7")
            split = [] of {String, String}
            text.split('&', MAX_PAIRS + 1) do |pair|
              name, _, value = pair.partition('=')
              split << {name, value}
            end
            pairs(split, found)
          end
        end

        private def pairs(pairs : Array({String, String}), found : Array(Filter)) : Nil
          pairs.each_with_index do |(name, value), i|
            return if i >= MAX_PAIRS
            if name.bytesize <= MAX_NAME && (name.includes?("__") || name.includes?('[') || name.includes?("%5"))
              filter(decoded(name), value).try { |f| found << f }
            elsif value.starts_with?('{') || value.starts_with?("%7B") || value.starts_with?("%7b")
              # GraphQL sends its variables by GET too.
              json(decoded(value), found, name) unless name == "variables"
            end
          end
        end

        private def decoded(text : String) : String
          text.includes?('%') || text.includes?('+') ? URI.decode_www_form(text).scrub : text
        rescue ArgumentError
          text
        end

        private def filter(name : String, value : String) : Filter?
          if name.includes?('[')
            ransack(name, value) || bracketed(name)
          else
            django(name)
          end
        end

        # `author__password__startswith`.
        private def django(name : String) : Filter?
          parts = name.split("__")
          return if parts.size < 2 || parts.any?(&.empty?) || !DJANGO.includes?(parts[-1])
          judge(name, parts[-2], parts[-1])
        end

        private def ransack(name : String, value : String) : Filter?
          return unless m = OrmFilterParam.ransack.match(name)
          secret = OrmFilterParam.secret?(m[1])
          Filter.new(name, secret) if secret || m[2]? || (m[3]? && (OrmFilterParam.text.matches?(value) || OrmFilterParam.text_column.matches?(m[1])))
        end

        # `filters[author][email][$contains]`.
        private def bracketed(name : String) : Filter?
          steps = name.split('[').map(&.rchop(']'))
          # `[$in][0]` and `[$in][]`.
          while steps.size > 1 && (steps[-1].empty? || steps[-1].to_i?)
            steps.pop
          end
          operator = steps.pop
          path = steps.reject { |step| step.to_i? || step.empty? }
          column(path, operator).try { |(column, op)| judge(name, column, op) }
        end

        # The column and the operator behind `path`, when the two are a filter: the operator is written as one
        # (`$contains`, `_contains`), or something above says filter, or the column is a secret. `alone` says
        # whether there are only operators beside it.
        private def column(path : Array(String), operator : String, alone : Bool? = nil) : {String, String}?
          op = bare(operator)
          return unless operator?(op)
          names = path.reject { |step| LOGIC.includes?(bare(step)) }
          # The first name is the parameter's own.
          root = names.index { |step| ROOTS.includes?(step.downcase) }
          column = names.last? || return
          return if root == names.size - 1
          marked = operator.starts_with?('$') || (operator.starts_with?('_') && root)
          {column, op} if marked || plain?(names, op, !root.nil?, alone)
        end

        # Is an operator without a sign of its own one here?
        private def plain?(names : Array(String), op : String, rooted : Bool, alone : Bool?) : Bool
          # `{"query":{"more_like_this":{"fields":[…],"like":"…"}}}`, not `{"startsWith":"a","ignoreCase":true}`.
          return alone != false || !PLAIN.includes?(op) if rooted
          return false if alone == false || (alone && schema?(names, op))
          OrmFilterParam.secret?(names.last) || op.ends_with?("swith")
        end

        private def operator?(op : String) : Bool
          PARTIAL.includes?(op) || WHOLE.includes?(op)
        end

        private def schema?(names : Array(String), op : String) : Bool
          PLAIN.includes?(op) || names.any? { |name| SCHEMA.includes?(name.downcase) }
        end

        private def judge(name : String, column : String, op : String) : Filter?
          secret = OrmFilterParam.secret?(column)
          Filter.new(name, secret) if secret || PARTIAL.includes?(op)
        end

        private def bare(word : String) : String
          word.downcase.delete("$_\\-")
        end

        private def json(text : String, found : Array(Filter), under : String? = nil) : Nil
          return unless text.bytesize <= MAX_JSON && (OrmFilterParam.json_operator.matches?(text) || OrmFilterParam.json_lookup.matches?(text))
          root = Gori::RawJson.parse(text)
          return if graphql?(root) || root.as_a?.try(&.any? { |item| graphql?(item) })
          walk(root, under ? [under] : [] of String, found, [MAX_KEYS])
        rescue JSON::ParseException
        end

        private def graphql?(node : JSON::Any) : Bool
          return false unless object = node.as_h?
          # A search box sends its words as `query` too.
          GRAPHQL.any? { |name| object.has_key?(name) } || object["query"]?.try(&.as_s?).try(&.includes?('{')) || false
        end

        private def walk(node : JSON::Any, path : Array(String), found : Array(Filter), left : Array(Int32)) : Nil
          return if path.size > MAX_DEPTH
          if object = node.as_h?
            alone = object.each_key.all? { |key| operator?(bare(key)) || BESIDE.includes?(bare(key)) }
            object.each do |key, value|
              return if (left[0] -= 1) <= 0 || found.size >= MAX_FOUND
              if filter = member(path, key, value, alone)
                found << filter
              else
                walk(value, path + [key], found, left)
              end
            end
          elsif list = node.as_a?
            list.each { |item| walk(item, path, found, left) if item.as_h? || item.as_a? }
          end
        end

        private def member(path : Array(String), key : String, value : JSON::Any, alone : Bool) : Filter?
          return if value.as_h?
          name = (path + [key]).join('.')
          if key.includes?("__")
            django(key).try { |filter| Filter.new(name, filter.secret) }
          elsif path.last? == "q" && (filter = ransack("q[#{key}]", value.to_s))
            Filter.new(name, filter.secret)
          else
            # `{"contains":true,"label":"Name"}` describes a filter.
            return if !value.as_bool?.nil? && PARTIAL.includes?(bare(key))
            column(path, key, alone).try { |(column, op)| judge(name, column, op) }
          end
        end
      end
    end
  end
end
