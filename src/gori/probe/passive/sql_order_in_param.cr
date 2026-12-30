require "./rule"
require "./sent"
require "./site"

module Gori
  module Probe
    module Passive
      # A parameter that holds the `ORDER BY` of an SQL statement: `sort=publish_date desc,created_at desc`,
      # `orderBy=p.price ASC, p.name`. A bound parameter cannot stand there, so the server has pasted the value
      # into the statement, unless it compares it with a list. Low: try a function in place of the column.
      #
      # The whole value has to be such a list, with a direction, and something in it has to be SQL's and no
      # label's: a column with a `_`, a qualified or quoted one, or a function. `sort=price desc` is as often a
      # key of a menu, and `name asc,rating desc` a search service's. Interfaces that take the same words by
      # design and read them themselves are left out: OData, Solr and what is built on it, ArcGIS, Google's
      # APIs, ABP, MLflow, Odoo, LoopBack, Frappe, Bugzilla, WFS. `sql_in_param` has whole statements.
      class SqlOrderInParam < Rule
        def info : RuleInfo
          RuleInfo.new("sql_order_in_param", "SQL ORDER BY clause in request parameter",
            "Flags a sort parameter whose value is an SQL ORDER BY list (sort=created_at desc, orderBy=p.price ASC).",
            Category::INFOLEAK)
        end

        # Both are asked of the whole text, each in one pass.
        class_getter gate : Regex { Utf8.tolerant(/(?:\+|\s|%20|%09)(?:asc|desc)(?![a-z])|(?:rand|random|newid)(?:\(|%28)/i) }
        class_getter gate_name : Regex { Utf8.tolerant(/order|sort|sidx/i) }

        class_getter clause : Regex do
          column = /(?:[A-Za-z_]\w*+|`[^`]++`|"[^"]++"|\[[A-Za-z_][\w ]*+\])/
          function = /[A-Za-z_]\w++\((?:[^()]++|\([^()]*+\))*+\)/
          item = /(?:#{function}|#{column}(?:\.#{column})*+|\d{1,2})(?:\s++(?:asc|desc)(?!\w))?(?:\s++nulls\s++(?:first|last))?/i
          /\A\s*+(?:order\s++by\s++)?#{item}(?:\s*+,\s*+#{item})*+\s*+\z/i
        end

        # Rows in no order, which needs no direction.
        class_getter shuffle : Regex { /\A\s*+(?:rand|random|newid)\(\)(?:\s++limit\s++\d++)?\s*+\z/i }
        class_getter direction : Regex { /\s(?:asc|desc)(?![a-z])/i }
        # A column of a table, a function, a quoted name.
        class_getter column : Regex { /(?<![\w.])(?!_)[A-Za-z]\w*_\w|\w\.[A-Za-z_`"\[]|[`"\[]|\w\(/ }

        class_getter named : Regex { /\A(?:search|list|grid|page|query|result|default|db|sql)?(?:sort|order)(?:ing|by|order)?(?:column|field|key|clause|str|string|expr|expression|param|query)?\z|\Asidx\z/ }
        # A column of a search index: Solr's dynamic fields and CKAN's, and how well a hit fits.
        class_getter index : Regex { /(?<![\w.])(?:_?score|relevance|metadata_(?:modified|created)|views_(?:recent|total)|\w+_(?:s|ss|si|ssi|ssim|sort|dtsi|dtsim|i|is|isi|f|fs|l|ls|b|bs|bsi|t|tsi|tesim|string))\s++(?:asc|desc)(?![a-z])/i }

        # What stands beside it where the server reads the words itself.
        BESIDE = Set{"fl", "fq", "wt", "qf", "deftype", "facet", "facetfield", "skipcount", "maxresultcount", "pagetoken", "outfields", "returngeometry", "top", "expand", "typenames"}
        class_getter by_design : Regex { /\/(?:solr|odata|mlflow|web\/dataset|_vti_bin|_api|ghost\/api|dataentities|select|package_search|datastore_search|explore|api\/(?:method|resource))(?:[\/.]|\z)|\/buglist\.cgi\z|\/(?:feature|map|image)server(?:\/|\z)/i }
        HOSTS = {"googleapis.com", "google.com", "microsoft.com", "windows.net", "sharepoint.com", "dynamics.com", "salesforce.com", "force.com", "arcgis.com",
                 "unbxd.io", "unbxdapi.com", "dxpapi.com", "brsrvr.com", "socrata.com"}

        # Google's have a `pageToken` in place of these.
        class_getter numbered : Regex { /\A(?:p|pn|page(?:num|no|number|index)?|current(?:page)?|offset|skip|start|cursor|lastid)\z/ }

        LONGEST = 512

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (app = ctx.app) && (resp = app.response) && (200..299).includes?(resp.status)
          return unless (text = app.input_text) && SqlOrderInParam.gate.matches?(text) && SqlOrderInParam.gate_name.matches?(text)
          return if app.inputs.none? { |input| clause?(input) }
          return if by_design?(app) || Site.sender(app) || Sent.report?(app)
          found = app.inputs.select { |input| clause?(input) }.first(3).map do |input|
            "#{evidence_text(input.name, 32)} (#{input.where}): #{evidence_text(input.value.gsub(/\s*,\s*/, " / "), 80)}"
          end
          acc << Detection.new("sql_order_in_param", Category::INFOLEAK, ctx.host, ctx.url,
            "Client writes the ORDER BY of a database query", Store::Severity::Low, found.join(", "), ctx.fid)
        end

        private def clause?(input : Context::Input) : Bool
          value = input.value
          return false unless (4..LONGEST).includes?(value.bytesize) && SqlOrderInParam.named.matches?(Sent.bare(input.name))
          # LoopBack's, in its `filter`.
          return false if input.where == "query" && input.path.matches?(/\Afilter[.\[]/)
          if SqlOrderInParam.shuffle.matches?(value)
            return !input.path.starts_with?("variables") && Sent.bare(input.name).in?("order", "orderby", "sort", "sortby")
          end
          directions = value.scan(SqlOrderInParam.direction).size
          return false if directions == 0 || !SqlOrderInParam.clause.matches?(value)
          SqlOrderInParam.column.matches?(value) && !SqlOrderInParam.index.matches?(value)
        end

        private def by_design?(app : Context) : Bool
          host = app.host.downcase
          return true if HOSTS.any? { |name| host == name || host.ends_with?(".#{name}") } || SqlOrderInParam.by_design.matches?(Sent.path(app))
          names = app.inputs.map(&.name)
          return true if names.any? { |name| name.starts_with?('$') || BESIDE.includes?(Sent.bare(name)) }
          return true if aip?(app, names) || odoo?(app) || posthog?(app)
          # Solr's own number of rows, where jqGrid's stands beside its `sidx`.
          names.includes?("rows") && names.none?(&.in?("sidx", "sord")) && names.any?(&.in?("q", "start"))
        end

        # The first page of an API that follows Google's rules, which name the columns too.
        private def aip?(app : Context, names : Array(String)) : Bool
          names.any?(&.in?("pageSize", "page_size")) && names.none? { |name| SqlOrderInParam.numbered.matches?(Sent.bare(name)) } &&
            app.inputs.any? { |input| input.value.matches?(/\A(?:(?:create|update|delete|start|end)_time|display_name)(?:\s(?:asc|desc))?\z/i) }
        end

        # HogQL, in an object that says what it asks for.
        private def posthog?(app : Context) : Bool
          app.inputs.any? { |input| input.path == "query.kind" }
        end

        private def odoo?(app : Context) : Bool
          Sent.path(app).matches?(/\A(?:\/[a-z]{2}(?:_[A-Z]{2})?)?\/shop(?:\/|\z)/) && app.inputs.any?(&.value.matches?(/\A(?:list_price|create_date|website_sequence) (?:asc|desc)\z/))
        end
      end
    end
  end
end
