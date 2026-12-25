require "json"
require "../../ql"
require "../../scope"

module Gori
  module MCP
    class Tools
      # Parse + validate a QL query for a list tool. Returns the compiled Filter, or
      # an error Result to return as-is: an empty-match query is always rejected;
      # strict:true additionally rejects any query with dropped/invalid terms
      # (default lenient — matching the historical bare-array behavior). A blank
      # query yields EMPTY (match all).
      #
      # Lenient is not SILENT: the terms it dropped are appended to `dropped`, and the caller
      # writes them into its reply with `emit_ignored_terms`. `status:abc method:POST` ran as
      # `method:POST` and came back as every POST with nothing on it, while `gori run history`
      # printed "ignored … result is BROADER" for the same query — and this transport's caller
      # is the one with no stderr to read. A required argument, not an optional one, so a new
      # read tool cannot call this and forget to pass the warning on.
      #
      # `count_only` refuses a dropped term unless the caller says `strict:false` (#2019). A list
      # widened by a dropped term is still rows the caller can read and see the filter moved in; a
      # count is the one number it asked for, and "24 flows with status >= 500" is what scopes its
      # next send. `strict` defaults on there and off everywhere else, so the published rule (a
      # dropped term widens and is named) still holds for every reply that has rows.
      private def ql_filter_or_error(h, query : String?, dropped : Array(String),
                                     *, count_only : Bool = false) : QL::Filter | Result
        return QL::EMPTY if query.nil? || query.strip.empty?
        # The project's scope, so a `scope:in`/`scope:out` term compiles instead of being
        # dropped. Read per call rather than cached: an agent (or a peer process) can add a
        # scope rule between two list_history calls, and a cached lens would answer the first
        # rule set forever. `strict:` reads the same lens, or it would report a term the query
        # in fact applied.
        # Before the lens, which is a store read: a call that is going to be refused for the way
        # it is SPELLED must not go to the database on its way to the refusal (the same rule the
        # index pass in `list_history` states for its own write).
        if unknown = ql_unknown_field_error(h, query)
          return unknown
        end
        lens = Scope.ql_lens(store)
        filter = QL.parse(query, scope: lens)
        return ql_error(query) if QL.reject_empty?(query, filter)
        bad = QL.invalid_regex_terms(query)
        return ql_invalid_regex_error(query, bad) unless bad.empty?
        # The same lens the query compiled with, or the diagnosis disagrees with it about a
        # `scope:` term (see `QL.analyze`).
        analysis = QL.analyze(query, scope: lens)
        if bool_arg(h, "strict", count_only) && !analysis.clean?
          return count_only ? ql_count_dropped_error(query, analysis) : ql_strict_error(query, analysis)
        end
        dropped.concat(analysis.ignored)
        filter
      end

      # The terms `ql_filter_or_error` dropped, as two fields on a read tool's reply — the list,
      # and the sentence that says what it means. Written only when there is something to say,
      # so a clean query's reply is byte-for-byte what it was.
      #
      # `query` is the one the caller typed, not a tag-stripped residual: `dropped_term_shape`
      # reads that string, the same rule `ql_explain` and `gori run` share (#2107). BROADER
      # only when a dropped term still widens the query. A value split onto the next token
      # leaves free text, so the result is a different query. A lone `path~` has no following
      # word and still broadens. Required, and nil only when the caller was given no query:
      # a stand-in empty string would hide a split and call it BROADER.
      private def emit_ignored_terms(j : JSON::Builder, dropped : Array(String), query : String?) : Nil
        return if dropped.empty?
        j.field("ignored_terms") { j.array { dropped.each { |t| j.string t } } }
        hint, broadens = dropped_term_shape(dropped, query)
        relation =
          if hint && broadens
            "a DIFFERENT query than the one asked (#{hint}). A separate dropped term still makes " \
            "the result BROADER than the query asks for"
          elsif hint
            "a DIFFERENT query than the one asked (#{hint})"
          elsif broadens
            "BROADER than the query asks for"
          else
            "not the query that was written"
          end
        j.field "ignored_terms_note",
          "these query terms were unrecognized or invalid and were DROPPED, so the result is " \
          "#{relation} — fix them (ql_explain shows why), or pass strict:true " \
          "to refuse such a query instead"
      end

      # The split hint, and whether a remaining drop still widens. `emit_ignored_terms` and
      # `ql_count_dropped_error` both speak from this, so a count refusal cannot go back to
      # calling every drop BROADER while the row note names the polarity.
      private def dropped_term_shape(dropped : Array(String), query : String?) : {String?, Bool}
        typed = query || ""
        {QL.split_value_hint(typed), !QL.broadening_drops(dropped, typed).empty?}
      end

      # Refuse a query naming a `field:`/`field~` QL does not implement, instead of running the
      # free-text search `ql.cr`'s `field_cond` else-branch turns it into. `methd:GET` compiles to
      # a literal substring search over method/host/target, so it came back `[]` with no error on
      # it — "this project has no such traffic" and "you spelled `method` wrong" were the same
      # answer, and this transport's caller is a model that has no screen to notice on.
      #
      # `gori run history/sitemap/probe` has refused this since #884 (`--lenient` opts out), and
      # so do the two MCP tools that SAVE a query — `create_view` (SavedViews.unknown_fields) and
      # `create_color_rule` (Colormarker.unknown_fields). MCP's READ tools were the hole, and
      # `run.cr`'s comment exempted them on the grounds that `strict:` already offered this. It
      # did not, and could not: an unknown field free-texts, so it COMPILES, so `QL.analyze` puts
      # it in `applied` and `strict:` (which reports `ignored` + `invalid_regex`) never sees it.
      #
      # Refusal is the DEFAULT, and the escape hatch is `lenient`, for the reason `gori run`
      # spells out: an opt-in leaves the silent answer as what a caller who has not read this
      # gets. `QL.field_shaped?` keeps a pasted URL (`http://acme.test/x`) and an authority
      # (`acme.test:8443`) out of it — they name no field and are searched as text as before.
      private def ql_unknown_field_error(h, query : String) : Result?
        return nil if bool_arg(h, "lenient", false)
        use = QL.fields_used(query).find { |f| !QL.known_field?(f.name) }
        return nil unless use
        # Echoed with the operator it was WRITTEN with, so `body~` does not come back as `body:`.
        op = use.regex ? '~' : ':'
        near = QL.suggest_field(use.name)
        tail = "pass lenient:true to search it as literal text instead"
        msg =
          if near
            "unknown query field `#{use.name}#{op}` — did you mean `#{near}#{op}`? (#{tail})"
          elsif FilterAst::ID_FIELDS.includes?(use.name.downcase)
            # Pointed at THIS tool's id argument only when it has one (`ids` on list_history,
            # `flow_ids` on authorize_start): probe_scan, export_openapi and the rest do not, and
            # following the hint there was a second refusal (#1557).
            arg = %w[ids flow_ids].find { |a| declared_args[@calling]?.try(&.includes?(a)) }
            by_id = arg ? "use the '#{arg}' argument to" : "list_history's 'ids' argument can"
            "unknown query field `#{use.name}#{op}` — QL has no `#{use.name}:` field; " \
            "#{by_id} select flows by id (#{tail})"
          else
            "unknown query field `#{use.name}#{op}` — QL has no such field. " \
            "Fields: #{QL::FIELDS.join(' ')} (call ql_reference; #{tail})"
          end
        err(msg, "QUERY_SYNTAX", field: "query",
          details: JSON.parse({"unknown_field" => use.name, "suggestion" => near}.to_json))
      end

      # A `~` term with an uncompilable regex degrades to a never-match clause —
      # narrows the result to zero rather than dropping the term (which would
      # broaden, like a bad numeric term does). Unlike that broaden case, this is
      # ALWAYS an error, not gated behind strict: a silently-empty result set
      # looks identical to "no matching flows" to an automated caller.
      private def ql_invalid_regex_error(query : String, bad : Array(String)) : Result
        err("invalid query #{query.inspect}: regex term(s) failed to compile and would " \
            "silently match nothing: #{bad.join(", ")} (call ql_reference; fix the pattern or drop the term)",
          "QUERY_SYNTAX", field: "query",
          details: JSON.parse({"invalid_regex_terms" => bad}.to_json))
      end

      private def ql_strict_error(query : String, a : QL::TermAnalysis) : Result
        bad = (a.ignored + a.invalid_regex).uniq
        hint = QL.split_value_hint(query).try { |t| " (#{t})" }
        err("strict query rejected — unrecognized/invalid term(s): #{bad.join(", ")}#{hint} " \
            "(call ql_reference; omit strict to run leniently and drop them)",
          "QUERY_SYNTAX", field: "query",
          details: JSON.parse({"ignored" => a.ignored, "invalid_regex" => a.invalid_regex, "applied" => a.applied}.to_json))
      end

      # A count refuses a dropped term by default (see `ql_filter_or_error`). It names the
      # opt-in rather than leave `strict:false` for the caller to find. The relation is the
      # same four-way `emit_ignored_terms` uses: a split is DIFFERENT, a widening drop is
      # BROADER, both can be true, and a drop that narrows (an OR branch) is neither.
      private def ql_count_dropped_error(query : String, a : QL::TermAnalysis) : Result
        hint, broadens = dropped_term_shape(a.ignored, query)
        relation =
          if hint && broadens
            "the count would be of a DIFFERENT query than the one asked (#{hint}). A separate " \
            "dropped term still makes the count BROADER than the query asks for"
          elsif hint
            "the count would be of a DIFFERENT query than the one asked (#{hint})"
          elsif broadens
            "the count would be of a BROADER query than the one asked"
          else
            "the count would not be of the query that was written"
          end
        err("count_only refused: query term(s) #{a.ignored.join(", ")} are unrecognized or invalid " \
            "and would be DROPPED, so #{relation} " \
            "— fix them (ql_explain shows why), or pass strict:false to count with them dropped",
          "QUERY_SYNTAX", field: "query",
          details: JSON.parse({"ignored" => a.ignored, "applied" => a.applied}.to_json))
      end

      # Diagnose a QL query WITHOUT running it: applied vs ignored (dropped) vs
      # invalid-regex terms, the compiled SQL, and warnings — so a caller can catch
      # a silently-broadening typo or a never-matching regex before relying on results.
      @[Tool("ql_explain", unbound: true)]
      private def ql_explain(h) : Result
        query = str(h, "query")
        return err("missing required 'query'", "INVALID_ARGUMENT", field: "query") if query.nil? || query.strip.empty?
        # `ql_explain` is in `Tools::UNBOUND_SAFE` — it is a GRAMMAR tool, callable with no
        # project selected (an agent checking a query before it switches). `store` raises there,
        # so the lens is read only when there is one, and shape-only otherwise: a `scope:` term
        # still compiles (it is not reported as dropped), and the answer below says the project
        # question could not be asked instead of asserting it has no rules.
        bound = !unbound?
        lens = bound ? Scope.ql_lens(store) : QL::SCOPE_SHAPE_ONLY
        a = QL.analyze(query, scope: lens)
        filter = QL.parse(query, scope: lens)
        scope_unconfigured = bound && QL.uses_scope?(query) && !lens.configured?
        scope_unbound = !bound && QL.uses_scope?(query)
        # `QL.reject_empty?` is true when EVERY term was dropped, so the filter is `EMPTY` and
        # the compiled SQL is the literal `1` — it matches the WHOLE capture. This was reported
        # as `matches_nothing`, the exact opposite, in the same object that carried `"sql":"1"`:
        # `ql_explain{query:"host:"}` said the query matched nothing, so the reading an agent
        # takes from it is "loosen the filter" when the fix is the reverse. The other half of
        # the inversion was the never-match case — an uncompilable `~` pattern degrades to `(0)`
        # — which came back `matches_nothing:false` under a warning that said it matched nothing.
        # `saved_views` and `colormarker` have always worded this condition correctly ("matches
        # every flow — it would narrow nothing"); this is the same fact, named the same way.
        matches_all = QL.reject_empty?(query, filter)
        # A field QL does not implement free-texts its WHOLE token, so it compiles to a real
        # clause and `QL.analyze` files it under `applied` — this tool affirmed `methd:GET` as an
        # applied term while the query it described could only ever return nothing. Reported by
        # name, and counted into `refused_by_query_tools` now that the read tools refuse it.
        unknown = QL.fields_used(query).map(&.name).uniq!.reject! { |n| QL.known_field?(n) }
        # …and all three conditions are what `ql_filter_or_error` turns into a QUERY_SYNTAX
        # refusal, which is the one prediction this tool exists to make and never stated: a
        # caller that explained first was told the query would run.
        refused = matches_all || !a.invalid_regex.empty? || !unknown.empty?
        # Per tool: list_sitemap compiles only what its own `tag:` terms leave
        # (`Sitemap.split_tag_terms`), so `tag:admin` runs there and is refused by the other two.
        sitemap_refused = Sitemap.split_tag_terms(query).ql.try { |q| ql_refused?(q, lens) } || false
        refused_by = {"list_history", "list_sitemap", "probe_scan"}.select do |t|
          t == "list_sitemap" ? sitemap_refused : refused
        end
        # `QL.analyze` files a term under `applied` when it COMPILES, and both of these do: an
        # unknown field free-texts and a bad regex becomes a never-match clause. The query tools
        # refuse both, so `applied_terms` naming them described a query that never runs (#2020).
        # They stay where they are reported: `unknown_fields` and `invalid_regex_terms`. A `tag:`
        # term stays applied: list_sitemap runs it, and `unknown_fields` says only it does.
        not_applied = QL.unknown_field_terms(query).reject { |t| tag_term?(t) } + a.invalid_regex
        applied = a.applied.reject { |t| not_applied.includes?(t) }
        # A field written with its value on the next token: the empty term is dropped, but the
        # value survives as free text, so the result is not the broader query a drop promises.
        # One occurrence out per pair, so the same empty term dropped elsewhere still broadens.
        splits = QL.split_value_terms(query)
        broadening = QL.broadening_drops(a.ignored, query)
        Result.new(JSON.build do |j|
          j.object do
            j.field "query", query
            j.field("applied_terms") { j.array { applied.each { |t| j.string t } } }
            j.field("ignored_terms") { j.array { a.ignored.each { |t| j.string t } } }
            j.field("invalid_regex_terms") { j.array { a.invalid_regex.each { |t| j.string t } } }
            j.field("unknown_fields") do
              j.array do
                unknown.each do |n|
                  {name: n, did_you_mean: QL.suggest_field(n)}.to_json(j)
                end
              end
            end
            j.field "matches_everything", matches_all
            j.field "refused_by_query_tools", !refused_by.empty?
            j.field "refused_by", refused_by
            j.field "sql", filter.sql
            # Named, not inferred from an empty result: a `scope:` term on a project with no
            # scope rules compiles to a never-match clause, so the query runs clean and returns
            # nothing — and an agent has no way to tell that from "no flow matched". The
            # negation half is stated too, because it is the one direction that BROADENS.
            # nil, not false, with no project bound: "this project has no scope rules" and "there
            # is no project to ask" are different answers and the recovery differs.
            j.field "scope_rules_configured", bound ? lens.configured? : nil
            j.field("warnings") do
              j.array do
                # First, because it OVERRIDES the "dropped (broadens results)" line below: when
                # every term is dropped there are no results to broaden — the query becomes
                # match-all and is refused outright.
                if matches_all
                  j.string "every term was dropped, so this compiles to match-ALL (sql `1`) and " \
                           "list_history / list_sitemap / probe_scan REFUSE it (QUERY_SYNTAX) rather " \
                           "than return the whole capture — fix or drop the term(s), or pass an " \
                           "empty query to get the most recent rows"
                end
                j.string unknown_fields_warning(unknown, refused_by) unless unknown.empty?
                {QL.missing_colon_hint(query), QL.lowercase_operator_hint(query)}.each do |hint|
                  j.string hint if hint
                end
                splits.each { |(empty, rest)| j.string QL.split_value_message(empty, rest) }
                j.string "dropped (broadens results): #{broadening.join(", ")}" unless broadening.empty?
                unless a.ignored.empty? || refused
                  j.string "list_history with count_only REFUSES a query with a dropped term " \
                           "(QUERY_SYNTAX) rather than count a query other than the one written; pass " \
                           "strict:false to count anyway"
                end
                unless a.invalid_regex.empty?
                  j.string "invalid regex, matches nothing: #{a.invalid_regex.join(", ")} — " \
                           "list_history / list_sitemap / probe_scan REFUSE it (QUERY_SYNTAX); " \
                           "fix the pattern or drop the term"
                end
                if scope_unconfigured
                  j.string "no scope rules are configured, so nothing is in scope: `scope:in` and " \
                           "`scope:out` both match NOTHING here (and a negated `-scope:in` matches " \
                           "every flow) — #{add_scope_rule_hint}, or drop the term"
                end
                if scope_unbound
                  j.string "no project is selected, so the `scope:` term was compiled without one: " \
                           "call switch_project (or list_projects) and explain again to learn whether " \
                           "that project has scope rules at all"
                end
              end
            end
            # Not a warning: `host:example.com` is a correct query, and a `warnings` array that is
            # never empty is one a caller learns to skip. Written only when there is a term to name.
            unless (subs = QL.substring_terms(query)).empty?
              j.field("notes") { j.array { j.string substring_note(subs) } }
            end
          end
        end)
      end

      # Whether `ql_filter_or_error` answers `query` with QUERY_SYNTAX: every term dropped, an
      # uncompilable regex, or a field QL lacks. `ql_explain`'s verdict, for a query it did not
      # analyze itself (list_sitemap's residual).
      private def ql_refused?(query : String, lens) : Bool
        QL.reject_empty?(query, QL.parse(query, scope: lens)) || !QL.invalid_regex_terms(query).empty? ||
          QL.fields_used(query).any? { |u| !QL.known_field?(u.name) }
      end

      # `host:`, `path:` and `url:` read as equality and are substrings (`ql_reference` says so,
      # in a reference the caller may not have open): `host:demo.test` also counts
      # `api.demo.test`. Named on the query in front of the caller, with the anchored spelling of
      # each term, because the one-term answer it needs is a `~` it would otherwise have to derive.
      private def substring_note(subs : Array({String, String})) : String
        named = subs.map { |(term, anchored)| "`#{term}` (exact: `#{anchored}`)" }
        "#{named.join(", ")} #{subs.size == 1 ? "is a" : "are"} case-insensitive SUBSTRING match" \
        "#{subs.size == 1 ? "" : "es"}, not exact: `host:shop.test` also matches `cdn.shop.test`, " \
        "`path:/login` also matches `/login-old`. Use the anchored `~` form for an exact value"
      end

      # A `tag:` term as `Sitemap.split_tag_terms` takes it: list_sitemap's own field.
      private def tag_term?(source : String) : Bool
        source.lchop('-').downcase.starts_with?("tag:")
      end

      private def unknown_fields_warning(unknown : Array(String), refused_by : Array(String)) : String
        named = unknown.map do |n|
          if n.downcase == "tag"
            "`tag:` (list_sitemap's own sitemap-tag filter, which only it applies)"
          elsif near = QL.suggest_field(n)
            "`#{n}:` (did you mean `#{near}:`?)"
          elsif FilterAst::ID_FIELDS.includes?(n.downcase)
            "`#{n}:` (list_history's 'ids' argument selects flows by id)"
          else
            "`#{n}:`"
          end
        end
        "QL has no such field: #{named.join(", ")} — the whole token is searched as literal " \
        "TEXT, which is why it matches nothing; #{refused_by.join(" / ")} REFUSE it " \
        "(QUERY_SYNTAX) unless you pass lenient:true"
      end

      @[Tool("ql_reference", unbound: true)]
      private def ql_reference : Result
        Result.new({reference: QL::REFERENCE}.to_json)
      end

      private def ql_error(query : String) : Result
        msg =
          if reason = QL.reject_empty_reason(query)
            "invalid query #{query.inspect}: #{reason} (call ql_reference)"
          else
            "invalid query #{query.inspect}: did not match any field " \
            "(call ql_reference; e.g. host:example.com status:>=500 method:POST)"
          end
        err(msg, "QUERY_SYNTAX", field: "query")
      end

      # The tools/list schemas for the QL reference tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_ql_tools(j : JSON::Builder) : Nil
        tool j, "ql_reference",
          "The gori QL syntax reference for list_history/list_sitemap queries; read it before " \
          "writing complex ones." { }

        tool j, "ql_explain",
          "Diagnose a gori QL query WITHOUT running it: applied, dropped (broadening) and " \
          "invalid-regex (match-nothing) terms, compiled SQL, warnings. `matches_everything` = " \
          "nothing narrowed; `unknown_fields` = `field:`s QL lacks (they match nothing); " \
          "`refused_by` = which of list_history / list_sitemap / probe_scan would answer " \
          "QUERY_SYNTAX (list_sitemap takes its own `tag:`); `notes` = host:/path:/url: substring " \
          "terms with their exact form." do |s|
          s.field "query", strprop("the gori QL query to analyze"), required: true
        end
      end
    end
  end
end
