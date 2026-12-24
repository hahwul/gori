require "db"
require "./filter_ast"
require "./proto"        # Proto::Kind, used by the `proto:` term below
require "./flow_source"  # FlowSource::Kind, used by the `src:` term below
require "./cache_status" # CacheStatus::Signal, used by the `cache:` term below
require "./client_tag"   # ClientTag.valid?, used by the `client:` term below

module Gori
  # The query language (DESIGN.md §4): a Lucene/KQL-style boolean filter over the
  # captured flows, compiled to a SQL WHERE fragment + bound params (values are
  # always parameterised — never interpolated — so the projection columns stay
  # injection-safe). The analysis surface; QL is how you find things (P8: pull).
  #
  #   host:acme status:>=500            # AND of terms (whitespace)
  #   (host:a OR host:b) -method:GET    # OR, grouping, negation
  #   -host:cdn  status:5xx  login      # negation, status class, free text
  #   body:token                        # scan request/response body bytes
  #   size:>10000 dur:>=500 dur:<2s     # total bytes (req+resp) / latency (ms; ms|s)
  #   reqsize:>1000 respsize:<500       # request-only / response-only byte size
  #   header:set-cookie                 # substring over request/response head bytes
  #   scope:in  scope:out               # the project's scope rules, `s` lens off or on
  #   body~secret\d+  host~^api\.       # `~` = regex (host path url method scheme header body)
  module QL
    # `:` fields:  see FIELDS below (the list every surface reads).
    # `~` regex on: REGEX_FIELDS below (host path url method scheme header body ws, and the
    #               req./resp. sides of header and body)   (+ bare words = free text).
    # Comparison ops (<= >= < > =) apply to status/size/reqsize/respsize/dur.
    #
    # QL is not only History's: a Colormarker rule's condition is a QL string too, matched
    # against the flow it would paint (see `Colormarker`). `InterceptFilter` — the hold gate and
    # extract-rule condition — speaks the same grammar over the SUBSET of fields a live,
    # uncaptured message can answer. One language, three surfaces, no dialects.
    struct Filter
      getter sql : String # safe to splice into "WHERE ..."; values are in `args`
      getter args : Array(DB::Any)
      # The same filter split as `<FTS phrase> AND <rest sql, rest args>`, when its top level is
      # an AND (or a lone term) holding a positive `body:` index term. `sql` stays complete —
      # every other caller splices it as before — and only `Store#search` reads this: driving
      # the query from `flows_fts` lets FTS5 hand rowids out newest-first and stop at LIMIT,
      # where `id IN (SELECT rowid …)` materialises every match first (593 ms → 1.2 ms for a
      # common needle at 500k flows). OR, NOT and a negated term keep the IN form only.
      getter fts_driver : {String, String, Array(DB::Any)}?

      def initialize(@sql : String, @args : Array(DB::Any), @fts_driver : {String, String, Array(DB::Any)}? = nil)
      end

      # Does answering this filter read the trigram index? `body:` is the only term that
      # compiles to a `flows_fts` subquery — and only when compiled with `fts: true`, the
      # default (see `body_cond`) — and nothing else mentions that table, so matching the name
      # is exact rather than heuristic. (Free text does NOT: it compiles to a substring test
      # over method/host/target. This comment claimed otherwise for a while; the test was
      # always right and only its explanation was wrong.)
      # Callers use it to decide whether a stale index would corrupt their answer:
      # indexing is off-commit (Store V4), so a one-shot surface drains the backlog first
      # (Store#index_pending!) while a live one reports Store#fts_backlog instead of stalling.
      def uses_fts? : Bool
        @sql.includes?("flows_fts")
      end
    end

    EMPTY = Filter.new("1", [] of DB::Any)

    # The project's in-scope predicate, as a `scope:` term sees it. `predicate` is the
    # include/exclude fragment `Scope#filter(force: true)` builds — the SAME fragment
    # `gori run history --in-scope` and the TUI's `s` lens apply, threaded in rather than
    # respelled, so `scope:in` IS that predicate and inherits its SQL⇄in-memory parity
    # (PR #688) instead of re-earning it.
    #
    # nil `predicate` means the project has NO scope rules — nothing is in scope, so NEITHER
    # spelling matches (see `scope_cond`). The wrapper exists because that state has to be
    # distinguishable from "this surface cannot answer scope at all", which is `scope: nil` at
    # `parse` and DROPS the term; `Filter??` is not a type Crystal has.
    record ScopeLens, predicate : Filter? do
      # Does the project have scope rules at all? The one question a surface asks to decide
      # whether to say "nothing is in scope" out loud (`ql_explain`, the delete refusal).
      def configured? : Bool
        !@predicate.nil?
      end
    end

    # The lens for a caller checking only a query's SHAPE — does a term drop, does the whole
    # thing fold to match-all — with no project in hand: `Colormarker.unusable_reason`, the
    # `history delete` pre-store guard, `Run.warn_query_terms`. It answers as an unconfigured
    # project, and the shape is identical either way (`scope:in` compiles to a never-match
    # clause, not to nothing), where the honest-looking alternative — passing nil — would
    # report every `scope:` term as DROPPED at exactly the surfaces whose job is to refuse a
    # dropped term.
    SCOPE_SHAPE_ONLY = ScopeLens.new(nil)

    # The scope/QL-matching URL for a STORED flow: `scheme://authority` + `target`, UNLESS
    # `target` is already ABSOLUTE-FORM (case-insensitive `http://`/`https://` — the wire
    # shape a plain-HTTP forward-proxy request arrives in), in which case it already
    # carries scheme+authority and stands in for the whole URL as-is (mirrors
    # Store::FlowRow.absolute_form?'s Crystal-side check — kept case-insensitive in sync
    # by hand, one's SQL, one's Crystal). Shared by the `url~` field below and Scope's
    # string/regex rule matching (scope.cr) so both agree on every row.
    #
    # The ELSE arm is `Gori::Url.request_url` spelled in SQL, branch for branch, and each
    # branch is there because the two transports disagreed without it (#884):
    #   * the PORT, with the scheme default elided — an absolute-form target carries
    #     `host:port` already, so `url:8443` matched a plaintext forward-proxy flow and
    #     silently missed the CONNECT-tunnelled flow beside it on the same port. The same
    #     asymmetry made a scope EXCLUDE on a port fail OPEN over TLS.
    #   * the IPv6 BRACKETS, so a `::1` capture reads as `https://[::1]:8443/x`.
    #   * the leading `/` for a target that is not origin-form (`OPTIONS *`).
    # `FlowRow#url` builds the same string in Crystal, so the History url column, a `url:`
    # query and a scope EXCLUDE now all read one spelling. Scope INCLUDES read
    # `URL_EXPR_NO_PORT` below instead — see there for why the two cannot be one.
    URL_EXPR = "(CASE WHEN lower(substr(target, 1, 7)) = 'http://' OR lower(substr(target, 1, 8)) = 'https://' " \
               "THEN target ELSE (scheme || '://' " \
               "|| (CASE WHEN instr(host, ':') > 0 AND substr(host, 1, 1) <> '[' THEN '[' || host || ']' ELSE host END) " \
               "|| (CASE WHEN port = (CASE WHEN scheme = 'https' THEN 443 ELSE 80 END) THEN '' ELSE ':' || port END) " \
               "|| (CASE WHEN target = '' OR substr(target, 1, 1) = '/' THEN target ELSE '/' || target END)) END)"

    # The same URL WITHOUT the port — what a scope INCLUDE is matched against
    # (`Scope.rule_cond`), and the spelling every url-level rule in the wild was written for.
    #
    # A scope include is an allowlist entry, and gori's allowlist has never had a port
    # dimension: a `host` rule matches the bare host on every port by construction, Discover
    # strips the port before asking (#407), and `Outbound.scope_url` does the same for every
    # active tool. So an operator's `include string "https://acme.test/api/"` means "that path
    # on that host", and an origin on :8443 must not fall out of scope — under the sandbox that
    # would BLOCK traffic the operator explicitly scoped in (it deadlocks `Tls::Tunnel`'s own
    # #492-step-4 spec, which scopes a real h2 origin on an ephemeral port that way). The
    # EXCLUDE side takes `URL_EXPR` instead, because a carve-out that cannot name a port is the
    # fail-OPEN this split exists to close, and widening an exclude only ever blocks more.
    URL_EXPR_NO_PORT = "(CASE WHEN lower(substr(target, 1, 7)) = 'http://' OR lower(substr(target, 1, 8)) = 'https://' " \
                       "THEN target ELSE (scheme || '://' || host || target) END)"

    # `Gori::Url.origin_path` spelled in SQL: what `path:` reads. A plaintext forward-proxy
    # flow keeps its ABSOLUTE-form target (P7), so matching `target` raw made `path~^/admin`
    # miss it while `path:http` and `path:<port>` matched every such flow. The authority ends
    # at the first '/', '?' or '#' — each `instr` gets a sentinel so a missing one sorts last —
    # and whatever follows gets a leading '/' when it has none (a pathless query, or nothing).
    # The leading `substr(target, 1, 1) = '/'` arm is the origin-form fast path: such a target
    # cannot start with a scheme, so the general arm would return it unchanged too, and it is
    # nearly every row — a no-match `path:` scan does half the per-row work (16.7 → 8.5 ms at 100k).
    private PATH_REST = "substr(target, instr(target, '://') + 3)"
    private PATH_CUT  = "min(instr(#{PATH_REST} || '/', '/'), instr(#{PATH_REST} || '?', '?'), " \
                        "instr(#{PATH_REST} || '#', '#'))"
    PATH_EXPR = "(CASE WHEN substr(target, 1, 1) = '/' THEN target " \
                "WHEN lower(substr(target, 1, 7)) = 'http://' OR lower(substr(target, 1, 8)) = 'https://' " \
                "THEN (CASE WHEN substr(#{PATH_REST}, #{PATH_CUT}, 1) = '/' THEN substr(#{PATH_REST}, #{PATH_CUT}) " \
                "ELSE '/' || substr(#{PATH_REST}, #{PATH_CUT}) END) ELSE target END)"

    # What one term compiles to: a SQL fragment plus the values bound into its `?`s.
    alias SqlTerm = {String, Array(DB::Any)}

    # One-page reference for MCP clients / models. Kept in sync with the parser above.
    REFERENCE = <<-DOC
      gori QL filters captured HTTP flows:

        host:example.com status:>=500 method:POST   # AND is implicit (whitespace)
        host:api AND status:5xx                     # ...or spelled out
        host:api OR status:5xx                      # OR
        (host:a OR host:b) -method:GET              # parentheses group
        NOT (host:cdn OR host:static)               # NOT (or -) negates a term or group
        host:"my host"  "two words"                 # quotes keep spaces in one term
        -host:cdn login                             # negation + free-text search

      AND/OR/NOT count only UPPERCASE and unquoted ("AND" is a literal). Precedence NOT > AND > OR.

      Fields (: value match, a case-insensitive SUBSTRING on host path url header; ~ regex):
      path:/v1/ also hits /api/v1/x and host:shop.test hits cdn.shop.test — anchor: path~^/v1/ host~^shop\\.test$
        host port path method scheme proto status size reqsize respsize dur duration ttfb header body ws rpc llm url stub rewritten static src via scope cache

      Sides: header: and body: search REQUEST AND RESPONSE; prefix req. or resp. for one side —
      req.body:token resp.header:set-cookie -resp.body:abcd. req.size/resp.size = reqsize/respsize,
      resp.status = status, req.method/host/path/url = the bare field; request./response. work too.
      header: is a substring of the head, so header:authorization also hits X-Authorization-Debug;
      one header NAME: req.header~(?im)^authorization: (-req.header~… = requests without it).

      Comparisons (status port size reqsize respsize dur duration ttfb): status:>=500  size:>10000  ttfb:>2s (ms default; ms|s)
      Status class: status:5xx  status:4xx
      Protocol: proto:ws  proto:grpc  proto:sse  proto:http   HTTP version: proto:h1  proto:h2  proto:h3

      Short-circuited: stub:true|false — responses gori fabricated from a Match&Replace short-circuit
      rule, NO origin involved. Use stub:false before treating History as evidence.

      Rewritten: rewritten:true|false  rewritten:project/4  rewritten:global/3 — flows a Match&Replace
      rule CHANGED (a bare id is ambiguous: global and project rules number independently). A flow
      captured before gori recorded rules matches NEITHER true nor a rule (rewritten:false keeps it).

      Static assets: static:true|false — images, fonts, audio/video by response Content-Type (else
      path extension), 2xx/304 only; svg, JS, CSS, JSON and the like are never static.
      `-static:true` = the hide_static lens.

      Source: src:proxy  src:repeater  src:fuzzer  src:import  …  src:gori (every gori-sent request).
      Surface: via:tui  via:cli  via:mcp — the entry point that sent it (send_request records
      src:repeater, so via:mcp = what the agent sent; a proxy capture has no via:).
      CAUTION: a flow captured before gori recorded provenance matches NEITHER src: direction.

      Scope: scope:in  scope:out — the project's scope rules as a term (independent of any lens).
      With NO scope rules, scope:in and scope:out both match nothing (and -scope:in matches all);
      ql_explain says whether rules exist.

      Cache: cache:hit  cache:miss  cache:dynamic  cache:none — the RESPONSE HEADERS' caching signal.
      `hit` = served from a shared cache (positive Age, X-Cache: HIT, CF-Cache-Status hit);
      `miss` = a cache went to origin (X-Cache: MISS, X-Cache-Hits: 0); `dynamic` = declared
      uncacheable (no-store, bare private, CF DYNAMIC); `none` = no verdict (no cache headers, or
      neutral ones: Age: 0, field-limited private="set-cookie", a vendor value gori
      does not recognise). Headers, not proof: confirm a hit with a no-session re-request.

      WebSocket messages: ws:needle (case-insensitive substring)  ws~regex — TEXT/BINARY messages in
      either direction; unindexed scan. -ws:x keeps flows with no matching (or no) messages.

      JSON-RPC / MCP: rpc:tools/call  rpc:tools/ — REQUEST body is a JSON-RPC call whose method starts
      with the value (case-sensitive); unindexed, compressed bodies are not read, and a nested "method"
      key counts too.

      LLM API calls: llm:true|false  llm:claude — REQUEST body has a "model" and "messages" or "input"
      (OpenAI chat/responses, Anthropic messages, on any host). Any other value is a case-insensitive
      SUBSTRING of the model name. Unindexed, compressed bodies are not read, and an embeddings
      request (model + input) matches too.

      Regex (~): host~^api\\.  body~secret\\d+  path~/admin — on host path url method scheme header body
      ws (and req./resp. header/body). Case-sensitive; (?i) folds. `~` on another QL field is DROPPED;
      on a name that is not a QL field the whole token is free text.

      body: USES A BOUNDED INDEX: only the FIRST 8 KiB of each side, and no binary or compressed body.
      So body: can MISS content that is there. body~regex scans the stored bytes with no cap — use it
      when body: comes back empty.
      A chunked body: body: reads it reassembled; body~ reads the stored bytes, chunk-size lines
      included, so a chunk boundary can split what a regex looks for.
      NEITHER READS A COMPRESSED BODY (gori stores wire bytes): body: skips it and body~ sees the
      compressed bytes. Under NEGATION, -body:secret KEEPS every compressed response, so a "clean"
      result has not looked. Probe custom rules decode; QL does not.

      Free text (no field:): substring of method, host or target (case-insensitive).

      Errors: a term with an invalid value (status:>=foo) or unknown value is DROPPED and the rest
      applies — a dropped term BROADENS the result, and inside NOT/OR it can shift what matches
      (NOT (host:x AND size:>bogus) = NOT host:x). An all-invalid query is rejected, not match-all.
      An invalid `~` regex is a HARD ERROR. strict:true or ql_explain names dropped terms;
      list_history count_only refuses a dropped term unless strict:false.
      DOC

    # A non-blank user query must compile to at least one clause. EMPTY means every
    # token was dropped (bad field, bad numeric, invalid regex) — matching all flows,
    # which is the opposite of what the caller asked for.
    def self.reject_empty?(query : String, filter : Filter) : Bool
      !query.strip.empty? && filter == EMPTY
    end

    # When `reject_empty?` is true (a non-blank query compiled to EMPTY), explains which
    # term is invalid and why, rather than reporting a generic "no valid terms".
    def self.reject_empty_reason(query : String, scope : ScopeLens? = nil) : String?
      bad_regex = invalid_regex_terms(query)
      return "invalid regex in #{bad_regex.first}" unless bad_regex.empty?

      terms = FilterAst.terms(FilterAst.parse(query))
      terms.each do |term|
        next if term_to_sql(term, scope: scope)
        if reason = dropped_term_reason(term.text, scope)
          return "invalid filter in `#{term.source}` — #{reason}"
        else
          return "invalid filter in `#{term.source}`"
        end
      end

      if u = FilterAst.unknown_field(query, FilterAst::SEPS_FIELD_REGEX,
           ->(name : String, op : Char) { known_field?(name, op == '~') },
           SIDE_PREFIXES, CANDIDATE_FIELDS)
        return FilterAst.unknown_field_note(u)
      end

      nil
    end

    # Explains why a field term was dropped during compilation (returned nil from term_to_sql),
    # or nil if the term is valid / compiles normally.
    def self.dropped_term_reason(text : String, scope : ScopeLens? = nil) : String?
      return nil if text.empty?
      split = split_field(text)
      return nil unless split
      raw_field, value, op = split
      field = canonical(raw_field)

      return regex_term_reason(field, raw_field, value) if op == :regex
      return "`#{raw_field}:` requires a value" if value.empty?

      if field == "status"
        status_term_reason(value)
      elsif reason = numeric_field_reason(field, value)
        reason
      elsif reason = enum_field_reason(field, value, scope)
        reason
      else
        content_or_prefix_reason(raw_field, field, value)
      end
    end

    private def self.regex_term_reason(field : String, raw_field : String, value : String) : String?
      return "empty regex pattern" if value.empty?
      return "regex matching (`~`) not supported for `#{raw_field}`" if advertised_name?(field) && !field.in?(REGEX_FIELDS)
      return "invalid regex pattern" unless valid_regex?(value)
      nil
    end

    private def self.status_term_reason(value : String) : String?
      _, rest = split_op(value)
      rest = rest.downcase
      is_class = rest.size == 3 && rest[1] == 'x' && rest[2] == 'x' && rest[0].ascii_number?
      return nil if is_class || rest.to_i?
      "status expects a number or class (e.g. 200, 5xx)"
    end

    private def self.numeric_field_reason(field : String, value : String) : String?
      case field
      when "size", "reqsize", "respsize"
        return nil if numeric_cond("size", value)
        "size expects a number (e.g. >1000, 50k)"
      when "dur", "duration", "ttfb"
        return nil if duration_cond(value, field == "ttfb" ? "ttfb_us" : "duration_us")
        "duration expects a number or unit (e.g. >500ms, 1.5s)"
      when "port"
        return nil if port_cond(value)
        "port expects a number (e.g. 8443, >=8000)"
      end
    end

    private def self.enum_field_reason(field : String, value : String, scope : ScopeLens?) : String?
      case field
      when "proto"
        return nil if proto_cond(value)
        "proto expects #{PROTO_VALUES.join(", ")}"
      when "src", "via"
        provenance_reason(field, value)
      when "cache"
        return nil if cache_cond(value)
        "cache expects #{CACHE_VALUES.join(", ")}"
      when "stub", "static", "rewritten"
        flag_reason(field, value)
      when "scope"
        return nil if scope_cond(value, scope || SCOPE_SHAPE_ONLY)
        "scope expects in or out"
      end
    end

    # The boolean fields, and `rewritten:`, which also names one rule.
    private def self.flag_reason(field : String, value : String) : String?
      if field == "rewritten"
        return nil if rewritten_cond(value)
        return "rewritten expects true, false or a rule as project/<id> or global/<id>"
      end
      return nil if flag_cond("col", value)
      "#{field} expects true or false"
    end

    # `src:` (which tool) and `via:` (which surface): the two "who sent it" vocabularies.
    private def self.provenance_reason(field : String, value : String) : String?
      return nil if (field == "src" ? src_cond(value) : via_cond(value))
      "#{field} expects #{CLOSED_VALUES[field].join(", ")}"
    end

    private def self.content_or_prefix_reason(raw_field : String, field : String, value : String) : String?
      case field
      when "body", "header", "ws", "rpc", "llm", "req.body", "resp.body", "req.header", "resp.header"
        return "value contains control characters" if value.each_char.any?(&.control?)
      else
        if prefix = SIDE_PREFIXES.find { |p| raw_field.starts_with?(p) }
          base = raw_field[prefix.size..]
          return "side prefix not supported on #{base}"
        end
      end
      nil
    end

    # Combines two filters with AND (used to layer the Scope lens over a query).
    def self.and(a : Filter, b : Filter) : Filter
      return b if a.sql == "1"
      return a if b.sql == "1"
      driver = if d = a.fts_driver
                 {d[0], "(#{d[1]}) AND (#{b.sql})", d[2] + b.args}
               elsif d = b.fts_driver
                 {d[0], "(#{a.sql}) AND (#{d[1]})", a.args + d[2]}
               end
      Filter.new("(#{a.sql}) AND (#{b.sql})", a.args + b.args, driver)
    end

    # Boolean structure (AND/OR/NOT, parentheses, quoting) comes from the shared
    # FilterAst grammar; QL only says what a single term compiles to. A term the
    # backend rejects (bad numeric, unknown proto) folds away, and a combinator left
    # with nothing folds away in turn — so a query whose every term was dropped
    # yields EMPTY, exactly as the old flat parser did.
    # `fts: false` compiles `body:` to the BLOB scan instead of the trigram-index subquery —
    # everything else is bit-for-bit the same query. It exists for a caller that cannot tolerate
    # the index's LAG rather than one that dislikes its bounds: indexing is off-commit (Store V4),
    # so the row captured a moment ago has no `flows_fts` row yet. A one-shot surface drains the
    # backlog first (`Store#index_pending!`) and a live one reports it (`Store#fts_backlog`), but
    # Colormarker can do neither — it answers "paint this row?" on the render path, for a row that
    # is often SECONDS old, and a colour that arrives whenever the indexer catches up is worse than
    # one computed the slow way. The scan reads the same bytes `body~` does, so `body:` here is
    # `body~` with a literal needle: no 8 KiB bound and no text-only rule. See `body_cond`.
    # `body_max` bounds how many BYTES of each side's body a `body:`/`body~` term reads, by
    # compiling the column as `substr(col, 1, N)`. nil (the default) reads all of it. It exists
    # for a caller on an INTERACTIVE path: a body is capped at capture time by
    # `Settings.capture_max` (2 MiB by default, and raisable), so an uncapped scan of one
    # screenful of cap-sized bodies measures ~460 ms — a visible stall, per screen, on the list
    # a proxy scrolls all day. `Rules::RULE_PREVIEW_BODY_MAX` made the identical trade for the
    # Rewriter's preview, and states the identical consequence: a match past the cap is missed.
    # Heads are NOT capped — a head is bounded by the codec long before it reaches here.
    # `scope` is the project's in-scope predicate (see `ScopeLens`), and it is what makes the
    # `scope:` field answerable: QL compiles SQL over the `flows` projection and has no way to
    # reach a project's scope rules, so a surface that wants the term has to hand the predicate
    # in. nil — the default — means this surface cannot answer scope, and a `scope:` term is
    # DROPPED and reported (`analyze`, `ql_explain`, `strict:`, `Colormarker.unusable_reason`)
    # rather than silently compiled to something. Threaded through `parse` rather than ANDed
    # onto the result by the caller so `scope:` is an ordinary term: it negates (`-scope:in`),
    # it groups (`NOT (scope:in OR host:cdn)`), and it can sit inside an OR.
    def self.parse(query : String, *, fts : Bool = true, body_max : Int32? = nil,
                   scope : ScopeLens? = nil) : Filter
      tree = FilterAst.build(FilterAst.parse(query)) { |t| term_to_sql(t, fts, body_max, scope) }
      return EMPTY unless tree
      args = [] of DB::Any
      Filter.new(wrap_sql(tree, args), args, fts_driver(tree))
    end

    # The first positive index term at the top level, and the rest of an AND around it (see
    # `Filter#fts_driver`). Matched on the exact fragment `fts_cond` emits: a negated term reads
    # `NOT (…)` and a grouped one sits under a NOT or OR node, so neither is taken.
    private def self.fts_driver(tree : FilterAst::Tree(SqlTerm)) : {String, String, Array(DB::Any)}?
      kids = tree.op.and? ? tree.children : [tree]
      i = kids.index { |k| k.op.leaf? && k.leaf[0] == FTS_MATCH_SQL } || return nil
      args = [] of DB::Any
      rest = kids.each_with_index.reject { |(_, j)| j == i }.map { |(k, _)| tree_sql(k, args) }.to_a
      {kids[i].leaf[1].first.as(String), rest.empty? ? "1" : "(#{rest.join(" AND ")})", args}
    end

    # A bare leaf/negation is parenthesised at the top so the fragment is always safe
    # to splice after "WHERE " and to AND with the Scope lens (QL.and).
    private def self.wrap_sql(tree : FilterAst::Tree(SqlTerm), args : Array(DB::Any)) : String
      sql = tree_sql(tree, args)
      tree.op.and? || tree.op.or? ? sql : "(#{sql})"
    end

    # Depth-first, left to right — `args` MUST be appended in the same order the `?`
    # placeholders are emitted, or every bound value shifts by one.
    private def self.tree_sql(tree : FilterAst::Tree(SqlTerm), args : Array(DB::Any)) : String
      case tree.op
      in .leaf?
        cond, cargs = tree.leaf
        args.concat(cargs)
        cond
      in .not? then "NOT (#{tree_sql(tree.children.first, args)})"
      in .and? then "(#{tree.children.map { |c| tree_sql(c, args) }.join(" AND ")})"
      in .or?  then "(#{tree.children.map { |c| tree_sql(c, args) }.join(" OR ")})"
      end
    end

    # A `~` (regex) term whose pattern fails to compile silently degrades to a
    # never-match "0" SQL clause inside term_to_sql/regex_cond (see there) — unlike
    # a bad numeric term (status:>=foo), which is simply DROPPED and lets the rest
    # of the query stand. That asymmetry means a query like `body~[bad` can zero
    # out an entire result set with exit 0 and no diagnostic. This surfaces those
    # terms so a caller can warn without changing match behaviour. Mirrors the
    # exact tokenization term_to_sql/regex_cond use, so it flags precisely the
    # terms that would compile to the never-match clause — no more, no less.
    def self.invalid_regex_terms(query : String) : Array(String)
      bad = [] of String
      FilterAst.terms(FilterAst.parse(query)).each do |term|
        field, value, op = split_field(term.text) || next
        next unless op == :regex && canonical(field).in?(REGEX_FIELDS)
        next if value.empty?
        bad << term.source unless valid_regex?(value)
      end
      bad
    end

    # Per-term diagnosis of a query for the MCP `ql_explain` tool and strict mode.
    # `applied` compiled to a real clause; `ignored` compiled to nothing and was
    # silently DROPPED (bad numeric/proto/empty → broadens the result); `invalid_regex`
    # compiled to a never-match clause (narrows to empty). Mirrors parse's tokenization.
    record TermAnalysis, applied : Array(String), ignored : Array(String), invalid_regex : Array(String) do
      def clean? : Bool
        ignored.empty? && invalid_regex.empty?
      end
    end

    # `scope` must be the SAME lens the query will be `parse`d with, or the diagnosis disagrees
    # with the compilation about one field: with no lens a `scope:` term is dropped, so a
    # surface that threads one and analyses without it reports a term it in fact applied.
    def self.analyze(query : String, *, scope : ScopeLens? = nil) : TermAnalysis
      applied = [] of String
      ignored = [] of String
      FilterAst.terms(FilterAst.parse(query)).each do |term|
        (term_to_sql(term, scope: scope) ? applied : ignored) << term.source
      end
      TermAnalysis.new(applied, ignored, invalid_regex_terms(query))
    end

    # Every field `field_cond` implements, in the order the reference lists them. THE list:
    # History's and Colormarker's completion pools, Colormarker's unknown-field refusal and the
    # docs all read it, so a field added to `field_cond` becomes offerable everywhere at once
    # instead of in the four hand-kept copies that used to drift.
    FIELDS = %w[host port path url method scheme proto status size reqsize respsize dur duration ttfb header body ws rpc llm stub rewritten static src via client scope cache
      req.header resp.header req.body resp.body]

    # The fields `~` compiles on. `method` and `scheme` are text columns like `host`, so a regex over
    # them costs nothing to offer — and `method~^P(OST|UT)$` is the one-term spelling of "every
    # write verb" that `method:` (exact) could only say as a three-way OR. Every OTHER known field
    # is a number, an enum or a predicate, and a `~` on one is dropped and reported (see
    # `regex_cond`) rather than free-texted: `status~5..` used to compile to a literal search for
    # the text `status~5..`, match nothing, and be reported CLEAN — with the bar painting it as a
    # field, because the name is one. Same trap as `req.status:`, same answer.
    REGEX_FIELDS = %w[host path url method scheme header body ws req.header resp.header req.body resp.body]

    # A `req.`/`resp.` prefix picks ONE SIDE of a field that has two. `header:`/`body:` search the
    # request AND the response, which is right for "find this string anywhere" and useless for the
    # question an operator actually asks more often — did the SERVER send it? There was no way to
    # say that at all: `size` was the only field with a side split, and it got one by growing two
    # hand-written twins (`reqsize`/`respsize`) rather than a rule.
    #
    # The prefix is that rule, and it is deliberately spelled INSIDE the existing `field:value`
    # token instead of as new grammar: `split_field` cuts at the first `:`/`~`, so `resp.body`
    # arrives as an ordinary field name and the lexer, the parser, the syntax highlighting and
    # Tab-completion all keep working untouched — `-resp.body:x` negates and `NOT (req.body:a OR
    # resp.body:b)` groups exactly as they did before. The alternative (a Caido-style
    # `resp.body.cont:"x"` grammar) would have bought the same expressiveness for a new operator
    # vocabulary, the loss of boolean NOT, and a migration of every rule string already stored in
    # `colormarker_rules.match_filter`.
    #
    # `res.` is accepted alongside `resp.` because the coin-flip between them fails SILENTLY:
    # an unknown field free-texts the WHOLE token (see `field_cond`'s else), so `res.body:secret`
    # returns nothing and reads as "no flow has that" rather than "you spelled the prefix the
    # other way". Completion offers `resp.` only, so there is still one spelling to learn.
    # `request.`/`response.` are here for the same reason: spelled out, the prefix was not one QL
    # owned, so `response.status:404` read as a `host:port` and matched nothing in silence.
    SIDES = {"req." => :req, "resp." => :resp, "res." => :resp, "request." => :req, "response." => :resp}

    # The fields only one side of an exchange has.
    ONE_SIDED_FIELDS = {:req => %w[host port path url method scheme], :resp => %w[status]}

    # Spellings QL ACCEPTS but does not OFFER. Three groups, one reason each:
    #
    #   `res.*`        the `resp.` coin-flip above, and the same two names spelled out.
    #   `req.size`     the namespace has to be uniform or it is a trap: someone who learns
    #   `resp.size`    `resp.body` will try `resp.size`, and the honest answer is that it already
    #                  exists under an older name. Aliasing costs one line; letting it free-text
    #                  costs a query that silently matches nothing.
    #   `resp.status`  a field only ONE side has, wearing that side's prefix: it can mean nothing
    #   `req.method`   else. The wrong side (`req.status`, `resp.host`) is still refused.
    #
    # Kept OUT of `FIELDS` so the completion pool stays one name per concept, and read through
    # `known_field?` so a surface that VALIDATES fields (Colormarker's unknown-field refusal)
    # cannot start rejecting a spelling that `field_cond` happily compiles.
    FIELD_ALIASES = begin
      # `source:` is the long spelling of `src:`. Same trap as `res.`: an unknown field
      # free-texts the whole token, so `source:repeater` would have matched nothing and read
      # as "no repeater flows" rather than "that is not the name". Completion offers `src:`
      # only, so there is still one spelling to learn.
      aliases = {"source" => "src"}
      SIDES.each do |prefix, side|
        own = side == :req ? "req" : "resp"
        aliases["#{prefix}size"] = "#{own}size"
        CONTENT_FIELDS.each { |f| aliases["#{prefix}#{f}"] = "#{own}.#{f}" unless prefix == "#{own}." }
        ONE_SIDED_FIELDS[side].each { |f| aliases["#{prefix}#{f}"] = f }
      end
      aliases
    end

    # Does QL implement this field name? THE membership test — `FIELDS` alone is the pool a
    # surface OFFERS, which is a strict subset of what it accepts. With `regex: true` the question
    # is the narrower "…under the `~` operator?" (`REGEX_FIELDS`), which is what a highlighter has
    # to ask to paint `status~5..` truthfully: the name is known, the term is still dropped.
    def self.known_field?(name : String, regex : Bool = false) : Bool
      return canonical(name).in?(REGEX_FIELDS) if regex
      FIELDS.includes?(name) || FIELD_ALIASES.has_key?(name)
    end

    # Is a `name:value` token even SHAPED like a field query — i.e. is reading `name` as a field
    # name a reading of what the operator wrote at all?
    #
    # `split_field` cuts at the first `:`/`~` unconditionally, which is right for COMPILATION: an
    # unknown name free-texts the whole token, so the SQL is the same either way. It is not right
    # for DIAGNOSIS. `Run.refuse_unknown_query_fields` turns "names a field QL does not implement"
    # into a refusal, and under that cut `gori run history http://acme.test/x` is a query naming
    # the field `http` — so pasting the URL of a request you just watched go by, the commonest
    # search this tool has, aborted with ``unknown query field `http:` ``. The grammar strips
    # quotes before any of this runs, so quoting it was no escape either; `--lenient` was.
    #
    # A KNOWN field is always a field use, whatever its value holds (`body~https?://x` names
    # `body`). For an unknown name, two shapes say it was never meant as one — both read off how
    # QL's own names are spelled rather than guessed:
    #
    #   * a value starting `//`: the token is `scheme://…`, a URL;
    #   * a name that is not an identifier: it must begin with an ASCII letter (so `12:34` — a
    #     timestamp, a port, an IPv6 run — is free text) and hold only letters, digits and `_`,
    #     plus `.` ONLY behind a `SIDES` prefix, since every dotted field QL has is a
    #     `req.`/`resp.`/`res.` one. `acme.test:8443` is an authority; `resp.bdy` is still a typo.
    #   * an UNDOTTED name no field is close to, over a value that is nothing but a PORT (one to
    #     five digits): the token is `host:port` for a host with no dot in it — `localhost:8080`,
    #     `api:3000`, the address of every dev server a proxy ever fronts — and the dot rule above
    #     cannot see it. "Close to" is `suggest_field`'s own tolerance, so a numeric-field typo with
    #     a numeric value (`stauts:500`, `sizee:100`) stays a refused typo with its suggestion
    #     attached. Dotted names never take this road: `req.status:200` is a namespace guess, and
    #     the SIDES rule already says so.
    #
    # Every typo of a real field passes all of this — `methd`, `hsot`, `resp.bdy`, `xyzzy` are
    # field-shaped, unknown, and still refused, which is the whole point of the refusal.
    # The rule itself now lives in `FilterAst.field_shaped?` — the Issues and Probe bars ask the
    # identical question of their own vocabularies, and the span highlighter asks it of all of
    # them, so a copy here would be the fourth spelling of one predicate. QL keeps the NAME
    # (every caller and its specs read `QL.field_shaped?`) and supplies the three things that
    # are its own: what it knows, the namespaces it advertises, and its suggester.
    # The `req.`/`resp.`/`res.` prefixes as an ARRAY, built once: `SIDES.each_key` is a
    # single-use Iterator (see `FilterAst.field_shaped?`), and this is read per token.
    SIDE_PREFIXES = SIDES.keys

    def self.field_shaped?(name : String, value : String) : Bool
      FilterAst.field_shaped?(name, value, known_field?(name), SIDE_PREFIXES) { suggest_field(name) }
    end

    # The shape the span highlighter wants: name, separator and value, one proc.
    #
    # `known_field?` is asked WITHOUT the operator, and that is the whole division of labour
    # between this and `spans`' `known`: the shape question is "does this name a QL field at
    # all", the known question is "do I implement it with THIS operator". Asking the shape
    # question with the operator loses the one signal `REGEX_FIELDS` exists to give — QL has
    # `status:` and no `status~`, so `status~404` is a field name whose term gets DROPPED, and
    # the bar must paint it muted rather than as plain text that will be searched.
    FIELD_SHAPED = ->(f : String, _op : Char, v : String) do
      FilterAst.field_shaped?(f, v, known_field?(f), SIDE_PREFIXES) { suggest_field(f) }
    end

    # The spelling a name QL does NOT implement most likely meant, or nil when nothing is close
    # enough that printing it would be help rather than a guess. Lives here beside `known_field?`
    # and for the same reason: the candidate pool is `FIELDS` + `FIELD_ALIASES`, and a surface
    # that re-derived it would keep suggesting a name QL had since renamed.
    #
    # An UNAMBIGUOUS prefix before edit distance, because the two disagree about the commonest
    # typo there is — a field name typed short. `meth` is two edits from `method` and two from
    # `path`, so distance alone answers `path`; `method` is the only candidate `meth` prefixes.
    #
    # Tolerance 2 (1 under four characters, where two edits is most of the word) is what makes
    # `hsot` → `host` work at all: a transposition costs two edits and Levenshtein's own default
    # tolerance refuses it. Wider than that stops being a suggestion — `ext` is within 3 of both
    # `dur` and `url`, and naming either would be inventing an intent.
    # `FIELDS` first so a tie resolves to the name completion OFFERS, not to an alias. The
    # prefix/distance rule itself is `FilterAst.suggest`, shared with the two bars that have
    # their own vocabulary; what QL owns is the pool.
    CANDIDATE_FIELDS = FIELDS + FIELD_ALIASES.keys

    def self.suggest_field(name : String) : String?
      return nil if name.empty? || known_field?(name)
      FilterAst.suggest(name, CANDIDATE_FIELDS)
    end

    # A bare word spelled `<field><op><value>` (`status>=400`, `host=api`) is a comparison typed
    # without its colon. It stays free text — the word may really be text someone searches for,
    # so the query and its result do not change — but it almost always matches nothing, and an
    # empty list then reads as "no such traffic". This names the colon form, for every surface
    # that explains an empty answer. A quoted or negated word was typed on purpose and is left
    # alone, as is a name `known_field?` does not know. nil when no term looks like one.
    MISSING_COLON = /\A([a-z][a-z0-9_.]*)(>=|<=|!=|>|<|=)([^<>=!].*)\z/i

    def self.missing_colon_hint(query : String) : String?
      # `status >= 400` parses as three bare words, so a run of up to three is read back as the
      # one comparison it was typed as — only when the operator typed it as one run
      # (`FilterAst.adjacent_runs`): `status OR >= 400` is not that comparison.
      FilterAst.adjacent_runs(query).each do |terms|
        hint = missing_colon_in(terms)
        return hint if hint
      end
      nil
    end

    private def self.missing_colon_in(terms : Array(FilterAst::Term)) : String?
      terms.each_index do |i|
        (1..3).each do |n|
          run = terms[i, n]
          break if run.size < n || run.any? { |t| t.negate? || t.source.includes?('"') }
          next unless m = MISSING_COLON.match(run.join(&.text))
          name, op, value = m[1].downcase, m[2], m[3]
          next unless known_field?(name)
          meant = case op
                  when "="  then "#{name}:#{value}"
                  when "!=" then "-#{name}:#{value}"
                  else           "#{name}:#{op}#{value}"
                  end
          return "`#{run.join(' ', &.source)}` is searched as text — did you mean `#{meant}`?"
        end
      end
      nil
    end

    # `host:a or host:b`: AND, OR and NOT count only in capitals, so the lowercase word is one
    # more term the row has to contain, and the answer is nearly always empty. It stays a word
    # (someone searches for "or"); this names the operator form. nil for a quoted or negated one,
    # and for a query that is only that word.
    def self.lowercase_operator_hint(query : String) : String?
      terms = FilterAst.terms(FilterAst.parse(query))
      return nil if terms.size < 2
      word = terms.find do |t|
        !t.negate? && !t.source.includes?('"') && t.text.upcase.in?("AND", "OR", "NOT")
      end
      word.try { |t| "`#{t.text}` is searched as a word — write `#{t.text.upcase}` for the operator" }
    end

    # A query whose words were read as text where syntax was meant: the hint for a surface that
    # names a dropped term elsewhere. `query_hint` is the whole set.
    # `own` names the fields the surface answers itself before QL sees the rest.
    def self.searched_as_text_hint(query : String, own : Enumerable(String) = FilterAst::EMPTY_NAMESPACES) : String?
      missing_colon_hint(query) || lowercase_operator_hint(query) || port_text_hint(query, own)
    end

    # `result:404`, `localhost:8080`: a name QL does not have over a value that could be a port is
    # read as an address and searched as text (`FilterAst.field_shaped?`), so nothing refuses it.
    # When it was meant as a field, or as an address the captured target does not spell, the
    # answer is empty and nothing said how the term had been read.
    def self.port_text_hint(query : String, own : Enumerable(String) = FilterAst::EMPTY_NAMESPACES) : String?
      FilterAst.terms(FilterAst.parse(query)).each do |term|
        next if term.negate? || term.source.includes?('"')
        next unless (s = split_field(term.text)) && s[2] == :field && FilterAst.port_like?(s[1])
        name = s[0]
        next if own.includes?(name) || field_shaped?(name, s[1]) || !(name[0].ascii_letter? || name.includes?('.'))
        return "`#{term.text}` is searched as text, not as a field — an address is `host:#{name} port:#{s[1]}`"
      end
      nil
    end

    # A known field written with its separator and then whitespace before the value (`path~` on
    # one line, `^/login` on the next). Whitespace is AND, so that is two terms: the empty
    # `path~` is DROPPED and `^/login` survives as FREE TEXT, a literal substring search of
    # method/host/target. The answer is therefore not a broader version of the regex the
    # operator wrote: it is a different, usually empty, one, and "dropped (broadens results)"
    # tells them the opposite of what happened. Each pair is {empty term, the term after it}, the
    # second only when it is a bare word: a `field:` beside the empty term is a term of its own,
    # and a quoted or negated word was typed on purpose. Pairs only words the operator typed as
    # one run (`FilterAst.adjacent_runs`), so `path~ OR x` and a quoted `"path~ x"` pair nothing.
    def self.split_value_terms(query : String) : Array({String, String})
      split_value_pairs(query).map { |(empty, rest)| {empty.source, rest.source} }
    end

    private def self.split_value_pairs(query : String) : Array({FilterAst::Term, FilterAst::Term})
      pairs = [] of {FilterAst::Term, FilterAst::Term}
      FilterAst.adjacent_runs(query).each { |run| split_value_pairs(run, pairs) }
      pairs
    end

    private def self.split_value_pairs(run : Array(FilterAst::Term), pairs : Array({FilterAst::Term, FilterAst::Term})) : Nil
      run.each_cons_pair do |t, nxt|
        # With its operator: `status~` is a field QL knows and drops under `~`, so the joined
        # `status~5..` would be dropped too and the hint would recommend a second dead query.
        next unless (s = split_field(t.text)) && s[1].empty? && known_field?(s[0], regex: s[2] == :regex)
        next if t.source.includes?('"') || nxt.negate? || nxt.source.includes?('"')
        next if (ns = split_field(nxt.text)) && field_shaped?(ns[0], ns[1])
        # The joined spelling has to be a term QL keeps, or the hint recommends a second dead
        # query: `status: >= 400` joins to `status:>=`, which is dropped too.
        joined = "#{t.text}#{nxt.text}"
        next unless term_to_sql(FilterAst::Term.new(joined, joined), scope: SCOPE_SHAPE_ONLY)
        pairs << {t, nxt}
      end
    end

    # The sentence for one `split_value_terms` pair, and the first one for a query. Spelled like
    # `missing_colon_hint`'s, because it is the same trap (text typed as a field, searched as
    # text) and the History and Sitemap empty states have one line to say it in.
    def self.split_value_message(empty : String, rest : String) : String
      "`#{empty} #{rest}` is two terms and `#{rest}` is searched as text — did you mean `#{empty}#{rest}`?"
    end

    def self.split_value_hint(query : String) : String?
      split_value_terms(query).first?.try { |(empty, rest)| split_value_message(empty, rest) }
    end

    # The dropped terms that really broaden `query`: a drop widens only inside a positive AND
    # (or a negated OR). A split field's value survives as free text, so exclude that field
    # by its position in the source. The same empty term can occur under another polarity.
    def self.broadening_drops(ignored : Array(String), query : String) : Array(String)
      return [] of String if ignored.empty?
      ast = FilterAst.parse(query) || return ignored.dup
      split_starts = split_value_pairs(query).map { |(empty, _)| empty.source_start }.to_set
      broadening_in_ast(ast, ignored.to_set).compact_map do |term|
        term.source unless split_starts.includes?(term.source_start)
      end
    end

    private def self.broadening_in_ast(ast : FilterAst::Node, dropped : Set(String)) : Array(FilterAst::Term)
      result = [] of FilterAst::Term
      if ast_survives?(ast, dropped)
        collect_broadening_drops(ast, dropped, false, result)
      else
        collect_dropped_leaves(ast, dropped, result)
      end
      result
    end

    private def self.ast_survives?(node : FilterAst::Node, dropped : Set(String)) : Bool
      case node
      when FilterAst::TermNode                   then !dropped.includes?(node.term.source)
      when FilterAst::NotNode                    then ast_survives?(node.child, dropped)
      when FilterAst::AndNode, FilterAst::OrNode then node.children.any? { |c| ast_survives?(c, dropped) }
      else                                            false
      end
    end

    private def self.collect_dropped_leaves(node : FilterAst::Node, dropped : Set(String), result : Array(FilterAst::Term)) : Nil
      case node
      when FilterAst::TermNode
        result << node.term if dropped.includes?(node.term.source)
      when FilterAst::NotNode
        collect_dropped_leaves(node.child, dropped, result)
      when FilterAst::AndNode, FilterAst::OrNode
        node.children.each { |c| collect_dropped_leaves(c, dropped, result) }
      end
    end

    private def self.collect_broadening_drops(node : FilterAst::Node, dropped : Set(String),
                                              negated : Bool, result : Array(FilterAst::Term)) : Nil
      case node
      when FilterAst::NotNode
        collect_broadening_drops(node.child, dropped, !negated, result)
      when FilterAst::AndNode
        collect_group_drops(node.children, dropped, negated, !negated, result)
      when FilterAst::OrNode
        collect_group_drops(node.children, dropped, negated, negated, result)
      end
    end

    private def self.collect_group_drops(children : Array(FilterAst::Node), dropped : Set(String),
                                         negated : Bool, drop_broadens : Bool, result : Array(FilterAst::Term)) : Nil
      children.each do |child|
        if ast_survives?(child, dropped)
          collect_broadening_drops(child, dropped, negated, result)
        elsif drop_broadens
          collect_dropped_leaves(child, dropped, result)
        end
      end
    end

    # Why a query that RAN might have come back empty for the way it was typed: a comparison
    # missing its colon, a lowercase `or`, or a field whose value whitespace split off. Every surface that explains
    # an empty answer asks this, so a new trap is named on all of them at once.
    def self.query_hint(query : String, own : Enumerable(String) = FilterAst::EMPTY_NAMESPACES) : String?
      searched_as_text_hint(query, own) || split_value_hint(query)
    end

    # `card`: a bare word searches the method, host and target, never a header or body, so a word
    # seen in a response finds nothing and the empty answer reads as "no such traffic". Asked
    # LAST, once no other reason explains the empty answer. nil for a word that spells an address
    # or a path, which is what a bare word is for.
    def self.bare_word_hint(query : String) : String?
      term = FilterAst.terms(FilterAst.parse(query)).find do |t|
        !t.negate? && split_field(t.text).nil? && t.text.each_char.any?(&.letter?) &&
          t.text.each_char.all? { |c| c.letter? || c.number? || c.in?('_', '-', ' ') }
      end
      term.try { |t| "`#{t.source}` searches method, host and path — `body:#{t.source}` searches bodies" }
    end

    # Is this dropped term a known field written with no value (`path~`, `-host:`)? Such a term
    # may be the front half of a split value, the one drop that does not broaden. A surface
    # that can see the whole query uses `broadening_drops`, which tells the two apart.
    def self.empty_field_term?(source : String) : Bool
      term = FilterAst.terms(FilterAst.parse(source)).first? || return false
      return false unless s = split_field(term.text)
      s[1].empty? && known_field?(s[0], regex: s[2] == :regex)
    end

    # The terms whose field QL does not implement (`fields_used`' reading, so a pasted URL names
    # none), as they were written. Such a term free-texts and so COMPILES, which puts it in
    # `analyze`'s `applied`; the MCP read tools refuse it, and a caller told it was applied would
    # read a refused query as one that runs.
    def self.unknown_field_terms(query : String) : Array(String)
      FilterAst.terms(FilterAst.parse(query)).compact_map do |term|
        next nil unless (s = split_field(term.text)) && field_shaped?(s[0], s[1])
        known_field?(s[0]) ? nil : term.source
      end
    end

    # The fields whose `:` is a SUBSTRING test an operator reads as an exact match: `host:shop.test`
    # also hits `cdn.shop.test`, `path:/login` also hits `/api/login`. `header:` and `body:` are
    # substrings too, but nobody reads those as equality. The anchor that says "exactly" is a `~`
    # term, which only the regex grammar can spell.
    SUBSTRING_FIELDS = %w[host path url]

    # Each `host:`/`path:`/`url:` term in `query` that names a WHOLE value, with the `~` term that
    # matches exactly that value: `host~(?i)^shop\.test$`, `path~"(?i)^/login([?]|$)"` (the path
    # column carries the query string, and the url one the whole target). `(?i)` because `:` is
    # case-insensitive and `~` is not, so the exact form must not also start comparing case.
    #
    # Only a value that starts where the column does: a path is always `/…` and a url always
    # `scheme://…`, so `path:login` or `url:a.test/x` is a FRAGMENT, a search that is meant to be
    # a substring, and no `^` form of it can match anything. Negation is kept (`-host:cdn` pairs
    # with `-host~(?i)^cdn$`). A value with whitespace is quoted, or the anchor would split the
    # same way the term would. The lexer also quotes literal quotes and closing parentheses
    # so the replacement works inside a boolean group. A target that includes a query or
    # fragment anchors at the end of that value, where any further question mark is data.
    #
    # The `-` is the one the SOURCE carries, not the term's effective negation: the suggestion
    # replaces the term as typed, and a `NOT` in front of it (`NOT host:a`, `NOT (-host:a)`) stays
    # in the query and negates the replacement too. Re-parsing the source asks the one place that
    # decides whether a leading `-` negates (`FilterAst.word_term`), so a quoted `"-x"` stays literal.
    def self.substring_terms(query : String) : Array({String, String})
      FilterAst.terms(FilterAst.parse(query)).compact_map do |term|
        next nil unless (s = split_field(term.text)) && s[2] == :field
        field, value = canonical(s[0]), s[1]
        next nil unless field.in?(SUBSTRING_FIELDS)
        next nil if value.empty?
        next nil if field == "path" && !value.starts_with?('/')
        next nil if field == "url" && !value.matches?(%r{\A[a-z][a-z0-9+.-]*://}i)
        tail = case
               when field == "host"        then "$"
               when value.matches?(/[?#]/) then "\\z"
               else                             "([?]|$)"
               end
        pattern = "(?i)^#{value.gsub(REGEX_META) { |c| "\\#{c}" }}#{tail}"
        typed_negate = FilterAst.terms(FilterAst.parse(term.source)).first?.try(&.negate?)
        {term.source, "#{typed_negate ? "-" : ""}#{field}~#{FilterAst.quote(pattern)}"}
      end
    end

    # The characters a literal needs escaped to stand for itself in a PCRE pattern. Narrower than
    # `Regex.escape`, which also escapes `/`, `-` and `#` and so spells `path~^/login` as
    # `path~^\/login`: valid, and not what anyone would type.
    REGEX_META = /[\\.+*?\[\](){}|^$]/

    # One line per field, for the surfaces that TEACH this language rather than parse it — the
    # completion row's description column and Help's Query page. Both used to be prose written
    # by hand next to the widget, which is why `FILTER_HINT` and `QUERY_HINT` disagreed with each
    # other and with `FIELDS` about what exists; a field is only really added when the thing that
    # EXPLAINS it is added too, so the explanation lives beside the parser.
    #
    # Kept short on purpose: it renders in one terminal column beside a field name, so anything
    # past ~46 characters is truncated rather than wrapped. Where a field has a bound that will
    # bite (the `body:` index, `path:` including the query string), the line spends its budget
    # naming the bound rather than restating the field name.
    FIELD_HELP = {
      "host"        => "server host — substring; host~ for regex",
      "port"        => "server port — exact; >= <= compare",
      "path"        => "path AND query string — substring",
      "url"         => "scheme://host + path — substring",
      "method"      => "exact — GET POST …; method~ for regex",
      "scheme"      => "exact — http or https; scheme~ for regex",
      "proto"       => "ws grpc sse http (+s = over TLS) · h1 h2 h3",
      "status"      => "code; classes (5xx) and >= <= compare",
      "size"        => "request + response bytes — >10k <1M",
      "reqsize"     => "request bytes only",
      "respsize"    => "response bytes only",
      "dur"         => "latency; ms unless suffixed — dur:>1.5s",
      "duration"    => "total response time — duration:>1.5s",
      "ttfb"        => "time to first byte — ttfb:>500ms",
      "header"      => "head bytes, BOTH sides — see req./resp.",
      "body"        => "body via index: 8 KiB/side, no compressed",
      "ws"          => "WebSocket text/binary messages — ws~ regex",
      "rpc"         => "JSON-RPC/MCP method prefix — rpc:tools/call",
      "llm"         => "LLM API call — true/false or model: llm:gpt",
      "stub"        => "true = gori answered it, origin never saw it",
      "rewritten"   => "a rule changed it — true/false or project/4",
      "static"      => "2xx image/font/media; not svg/css/js",
      "src"         => "who sent it — proxy repeater fuzzer … or gori",
      "via"         => "which gori surface sent it — tui cli mcp",
      "client"      => "client tag its proxy login named — exact",
      "scope"       => "in / out — the project's scope rules",
      "cache"       => "hit / miss / dynamic / none — from headers",
      "req.header"  => "request head bytes only",
      "resp.header" => "response head bytes only",
      "req.body"    => "request body only",
      "resp.body"   => "response body only",
    }

    # `scope:`'s WHOLE value vocabulary, not a sample — the field has exactly two spellings and
    # neither is guessable from its name (`scope:true` is the natural first try, and QL drops it).
    # It lives beside the field's own help rather than in a surface's pool because BOTH completion
    # backends need it: History's own value table and `InterceptFilter.suggest_values`, which is
    # what the colour-rule overlay completes QL's wider field list through. Written out twice, it
    # would silently keep offering two spellings the day the field learns a third.
    SCOPE_VALUES = %w[in out]

    # `cache:`'s WHOLE value vocabulary, for the same reason as `SCOPE_VALUES` — both completion
    # backends (History's value table and `InterceptFilter.suggest_values`) need it, and it must
    # not drift from what `cache_cond` accepts or what `Gori::CacheStatus` can produce. It is
    # exactly `CacheStatus::VALUES`, aliased here so a surface completes through `QL::` like every
    # other field and one edit to the classifier's enum reaches the pools.
    CACHE_VALUES = CacheStatus::VALUES

    # `proto:`'s WHOLE value vocabulary — the four application protocols and their TLS-qualified
    # spellings, which `Proto.split_transport` peels off before `Proto::Kind.parse?` sees the
    # rest. The plain form comes first in each pair: it is the broader answer, so `proto:w`
    # completes to `ws` before `wss`.
    #
    # Here, beside the field, for `SCOPE_VALUES`' reason — but with one caveat the other pools
    # do not have: `InterceptFilter` keeps its OWN, deliberately narrower `PROTO_VAL` for a hold
    # gate, where `grpc`/`sse` are decided from a captured response's Content-Type that does not
    # exist yet. This list is for the backends that answer over CAPTURED ROWS (History's bar and
    # the colour-rule overlay); see `InterceptFilter.suggest_values`, which picks between the two.
    #
    # `h1`/`h2`/`h3` name the HTTP version instead (`Proto::Version`), and come last so `h` + Tab
    # still completes to `http` first.
    PROTO_VALUES = %w[ws wss grpc grpcs sse sses http https h1 h2 h3]

    # The boolean fields' (`stub:`, `static:`) two canonical spellings. `flag_cond` also takes
    # yes/no/on/off/1/0, and a pool is deliberately not the place for every alias — it is the
    # place for the answer a reader can type without checking. Beside the fields for
    # `SCOPE_VALUES`' reason: History's bar and the colour-rule overlay both complete them, and
    # they are a closed pair in both.
    FLAG_VALUES = %w[true false]

    # The fields the one-line hints SAMPLE, in the order that reads best on a bar. A hint gets one
    # terminal row and `FIELDS` has eighteen entries, so something has to choose; choosing once
    # here — with a spec pinning every entry against `FIELDS` — beats each widget choosing for
    # itself in prose, which is exactly how three hint strings came to disagree about what exists.
    # `resp.body` earns its slot because a prefix nobody has seen cannot be guessed, where `host:`
    # would be typed by someone who never read a hint at all.
    # Six, not eight, and that ceiling is load-bearing: a hint is ONE row, and it has to fit the
    # field sample AND the operator tail inside 80 columns or the tail — the half a completion
    # pool can never teach — is what the terminal truncates away. Six chips leaves room for
    # `-term excludes` to survive the cut; the full list lives in Help's Query page.
    #
    # Ordered so a narrow surface sheds the GUESSABLE names first (`QuerySuggest.cold_hint` shrinks
    # the sample from the tail): `resp.body` sits third because a prefix nobody has seen cannot be
    # guessed, where `host:` gets typed by someone who never read a hint at all.
    HINT_FIELDS = %w[host path resp.body status method header]

    # `FIELD_HELP` for a name as the user spelled it (aliases inherit their canonical entry).
    def self.field_help(name : String) : String?
      FIELD_HELP[canonical(name)]?
    end

    # The places this language does something an operator would not predict. Every one of these
    # is a way a query can look CLEAN while not having looked — the direction that matters on a
    # security proxy, and the direction a field list can never warn about. They live here, beside
    # the code that causes them, and Help's Query page renders them verbatim.
    CAVEATS = [
      {"compressed bodies", "body: skips them, body~ reads the gzip — neither matches"},
      {"-body: on a big body", "the index stops at 8 KiB/side, so it KEEPS a deep hit"},
      {"path: vs the query string", "path: matches both, so -path:x drops ?q=x too"},
      {"status: dur: ttfb: respsize:", "pending flows never match, even with negation"},
      {"a dropped term broadens", "status:>=foo is ignored, not refused — use ql_explain"},
      {"a bad regex matches nothing", "body~[ is a HARD error, never silently dropped"},
      {"scope: with no scope rules", "nothing is in scope, so in AND out match nothing"},
      {"src: on a pre-0.4 flow", "provenance was not recorded, so it matches NEITHER direction"},
      {"static: on an error", "only 2xx/304 is static, so -static:true keeps errors"},
    ]

    # The grammar itself — everything that is NOT a field name, as {what you type, what it does}.
    # The one place an operator can learn that `-` negates, since a field-name completion pool can
    # never show it. Read by Help's Query page, so it cannot drift from the parser the way the
    # hand-written hint strings did.
    SYNTAX_HELP = [
      {"host:acme status:5xx", "space = AND (both must hold)"},
      {"host:a OR host:b", "OR; NOT > AND > OR, ( ) to group"},
      {"-path:/static", "leading - excludes — so does NOT path:/static"},
      {"NOT (host:cdn OR host:img)", "NOT or -( negates a whole group"},
      {"body~secret\\d+", "~ is regex; : is plain substring"},
      {"status:>=500 ttfb:>1.5s", ">= <= > < = on status port size dur duration ttfb"},
      {"resp.body:token", "req. / resp. picks one side of body: header:"},
      {"host:\"my host\"", "quotes keep spaces inside one term"},
      {"login", "a bare word searches method, host and path"},
    ]

    # The fields that read a message's CONTENT rather than its addressing — the ones a surface can
    # only answer with the bytes in hand (or a query that reads them). Named because "can this
    # backend answer the term?" is asked at three surfaces and each was spelling the list out for
    # itself.
    #
    # The `req.`/`resp.` spellings are deliberately NOT here. The one consumer
    # (`Colormarker::ROW_FIELDS`) derives itself by SUBTRACTING this from `InterceptFilter::FIELDS`,
    # which has no namespaced names to subtract — so a `resp.body:` rule already falls out of the
    # row tier and lands on the store tier, which is where it belongs. Adding them would be a
    # no-op that reads like a fix.
    CONTENT_FIELDS = %w[header body]

    # One field named by a query, its value as written, and whether it was written with the
    # regex operator. The value is carried because a caller routing a term to a backend may
    # need it: `Colormarker.row_answerable?` refuses a transport-suffixed `proto:` value.
    record FieldUse, name : String, regex : Bool, value : String

    # The fields `query` names, in order of appearance, one entry per TERM (so `host:a host~b`
    # reports both). A bare free-text word contributes nothing. Tokenized through exactly the
    # path `parse` compiles through — `FilterAst.terms` + `split_field`, the same pair `analyze`
    # and `invalid_regex_terms` use — so a caller asking "which fields does this need?" is asking
    # about the terms that will really be compiled, not about a second reading of the string.
    #
    # A token whose `name` half is not FIELD-SHAPED (`field_shaped?`) contributes nothing, for the
    # same reason a bare word does not: `http://acme.test/x` and `12:34` compile to free text, so
    # they name no field, and a caller that read them as one would report a field the query does
    # not have. Filtered here rather than at each caller so the refusals, the colour-rule tier
    # split and `unknown_fields` all get the one answer.
    def self.fields_used(query : String) : Array(FieldUse)
      FilterAst.terms(FilterAst.parse(query)).compact_map do |term|
        next nil unless split = split_field(term.text)
        field, value, op = split
        next nil unless field_shaped?(field, value)
        FieldUse.new(field, op == :regex, value)
      end
    end

    # The field/operator split, shared by compilation and diagnosis so the two can't
    # disagree about what counts as a term. The first ':' (field op) or '~' (regex op)
    # wins — whichever appears first — so a regex value may itself contain ':' (e.g.
    # body~https?://x). nil means free text: no separator, or a leading one (`:foo`).
    private def self.split_field(text : String) : {String, String, Symbol}?
      ci = text.index(':')
      ti = text.index('~')
      sep = [ci, ti].compact.min?
      return nil unless sep && sep > 0
      {text[0...sep].downcase, text[(sep + 1)..], ti == sep ? :regex : :field}
    end

    # `term.text` arrives already stripped of its quotes and `-` prefix by the grammar;
    # the negation rides on `term.negate?` and wraps whatever the field compiled to.
    private def self.term_to_sql(term : FilterAst::Term, fts : Bool = true,
                                 body_max : Int32? = nil, scope : ScopeLens? = nil) : SqlTerm?
      text = term.text
      return nil if text.empty?

      result =
        if split = split_field(text)
          field, value, op = split
          op == :regex ? regex_cond(field, value, text, body_max) : field_cond(field, value, text, fts, body_max, scope)
        else
          free_text(text)
        end
      return nil unless result

      cond, args = result
      {term.negate? ? "NOT (#{cond})" : cond, args}
    end

    private def self.field_cond(field : String, value : String, term : String,
                                fts : Bool = true, body_max : Int32? = nil,
                                scope : ScopeLens? = nil) : {String, Array(DB::Any)}?
      return nil if value.empty?
      # Resolve an accepted-but-not-offered spelling to its canonical name FIRST, so every arm
      # below (and `size_cond`'s own three-way switch) sees one name per concept.
      field = FIELD_ALIASES.fetch(field, field)
      case field
      when "host"                                then contains_cond("host", value)
      when "url"                                 then contains_cond(URL_EXPR, value)
      when "path"                                then contains_cond(PATH_EXPR, value)
      when "method"                              then {"upper(method) = ?", [value.upcase] of DB::Any}
      when "scheme"                              then {"scheme = ?", [value.downcase] of DB::Any}
      when "proto"                               then proto_cond(value)
      when "status"                              then status_cond(value)
      when "port"                                then port_cond(value)
      when "size", "reqsize", "respsize"         then size_cond(field, value)
      when "dur", "duration", "ttfb"             then duration_cond(value, field == "ttfb" ? "ttfb_us" : "duration_us")
      when "header", "req.header", "resp.header" then header_cond(value, side_of(field))
      when "body", "req.body", "resp.body"       then body_cond(value, fts, body_max, side_of(field))
      when "ws"                                  then ws_cond(value, regex: false, body_max: body_max)
      when "rpc"                                 then rpc_cond(value, body_max)
      when "llm"                                 then llm_cond(value, body_max)
      when "stub"                                then flag_cond("short_circuited", value)
      when "rewritten"                           then rewritten_cond(value)
      when "static"                              then flag_cond("static_asset", value)
      when "src"                                 then src_cond(value)
      when "via"                                 then via_cond(value)
      when "client"                              then client_cond(value)
      when "scope"                               then scope_cond(value, scope)
      when "cache"                               then cache_cond(value)
      else
        # A side prefix we OWN, on a field that side does not have. `req.status:200` is not a typo the
        # way `hosst:x` is — it is a correct guess at a namespace this module advertises, made by
        # someone the completion row and Help's Query page just taught `resp.body:`. Free-texting
        # it (the fallback below, right for any other unknown field) searches method/host/target
        # for the literal `req.status:200`, matches nothing, and reports the query CLEAN — which
        # is the exact "is it unsupported, or is the UI just not telling me?" question this
        # namespace was added to answer, asked again one field over.
        #
        # Dropping is louder in every direction that matters: `analyze` lists the term under
        # `ignored`, `ql_explain` and `strict:` name it, `reject_empty?` refuses a query that was
        # ONLY this, and `Colormarker.unusable_reason` refuses a rule carrying one. It does
        # broaden a surviving AND-chain, which this file elsewhere calls the dangerous direction —
        # the difference is that this broaden is REPORTED and the old narrow-to-zero was silent.
        return nil if side_prefixed?(field) && !FilterAst.dotted_authority?(field, value)
        # Unknown field — a typo (`hosst:x`) or a literal colon in a value (`time:12:00`):
        # free-text the WHOLE token (prefix included), not just the part after the ':'. This
        # mirrors regex_cond's fallback, searches what the user actually typed, and makes a
        # typo'd field self-evident (it matches nothing real) instead of silently searching
        # only the value. NOTE: `flag:` lands here too — gori has no flow-flag store yet
        # (Store#flags_for is a stub), so there is nothing to match; it free-texts like any
        # other unknown field rather than advertising an unimplemented filter.
        free_text(term)
      end
    end

    # The two boolean fields, one parser, so a spelling one learns the other has too:
    #
    #   · stub: — flows gori ANSWERED ITSELF from a short-circuit rule (#511), the ones no
    #     origin ever saw. `stub:true` isolates them for review; `stub:false` is the one an
    #     operator actually reaches for, to read History as traffic that really happened.
    #   · static: — images, fonts, audio/video (#1239). The rule lives in `StaticAsset.static?`
    #     and is applied ONCE, when a flow is written, into the `static_asset` column (V31).
    #
    # Both columns are NOT NULL DEFAULT 0, so both directions are NULL-free and `-stub:true`
    # behaves exactly like `stub:false`. An unrecognised value drops the term rather than
    # guessing, same as a bad proto:/status:.
    private def self.flag_cond(column : String, value : String) : {String, Array(DB::Any)}?
      flag?(value).try { |on| {"#{column} = #{on ? 1 : 0}", [] of DB::Any} }
    end

    # The spellings every flag term takes; nil for anything else.
    private def self.flag?(value : String) : Bool?
      case value.downcase
      when "true", "yes", "on", "1"  then true
      when "false", "no", "off", "0" then false
      end
    end

    # rewritten: — flows a Match&Replace rule CHANGED (#1589), read off `flow_rule_hits` (V49):
    # `true`/`false` for any rule, `project/4` / `global/3` for one. A flow captured before V49
    # has no record, so it matches neither `true` nor a rule (and `false` keeps it).
    private def self.rewritten_cond(value : String) : {String, Array(DB::Any)}?
      if ref = Store::RuleRef.parse?(value)
        return {"EXISTS (SELECT 1 FROM flow_rule_hits h WHERE h.flow_id = flows.id AND h.scope = ? AND h.rule_id = ?)",
                [ref.scope.label, ref.id] of DB::Any}
      end
      flag_cond("EXISTS (SELECT 1 FROM flow_rule_hits h WHERE h.flow_id = flows.id)", value)
    end

    # The hide-static lens — `static:false` as a ready filter. THE spelling every surface ANDs in
    # (the TUI's toggle, `gori run history|sitemap --hide-static`, MCP `hide_static`), so none of
    # them builds its own. Spelled `static_asset = 0` exactly, and ANDed as its own clause: that
    # is the predicate `idx_flows_sitemap_nonstatic` is partial on, and a `NOT (… = 1)` would not
    # let the planner use it.
    def self.hide_static : Filter
      Filter.new("static_asset = 0", [] of DB::Any)
    end

    # src: selects flows by WHERE THEY CAME FROM — `src:proxy` for traffic a client sent through
    # gori, `src:repeater` / `src:fuzzer` / … for a request one of gori's own tools put on the
    # wire, `src:import` for a capture read out of someone else's file, and `src:gori` for every
    # tool at once. See `Gori::FlowSource`.
    #
    # `src:gori` is built FROM the enum (`sent_by_gori?`) rather than as a hand-written IN-list,
    # so a workbench that learns to record joins the filter by existing. It is deliberately not
    # the complement of `src:proxy`: an imported flow is neither traffic gori observed nor
    # traffic gori sent, and folding it into either answers "is this evidence about the target?"
    # wrongly.
    #
    # NULL — a flow captured before the V17 columns existed — matches NEITHER direction, exactly
    # as a Pending flow falls out of both `status:` and `-status:`. The column has no default to
    # fall back on because gori was ALREADY recording repeater sends, fuzz hits, crawls and
    # imports before the migration, so a backfill would be inventing provenance. `QL::CAVEATS`
    # says so; the SRC column draws those rows as `—`.
    #
    # An unrecognised value drops the term rather than guessing, same as a bad proto:/status:.
    private def self.src_cond(value : String) : {String, Array(DB::Any)}?
      if value.downcase == "gori"
        tokens = FlowSource::Kind.values.select(&.sent_by_gori?).map(&.token)
        return {"source IN (#{Array.new(tokens.size, "?").join(",")})", tokens.map(&.as(DB::Any))}
      end
      FlowSource::Kind.parse?(value).try { |k| {"source = ?", [k.token] of DB::Any} }
    end

    # `src:`'s value vocabulary — every `Kind` token plus the `gori` union. Read by History's
    # own value-completion table and by `InterceptFilter.suggest_values` (the pool the colour-rule
    # overlay completes QL's wider field list through), so the two cannot offer different sets.
    # `SCOPE_VALUES`' reasoning, one field over.
    SOURCE_VALUES = FlowSource::Kind.tokens + ["gori"]

    # via: selects flows by the gori SURFACE that sent them (`flows.source_surface`), where src:
    # names the tool. NULL is a proxy capture (or a pre-V17 row); the guard keeps it out of every
    # positive match, so `-via:mcp` reads "everything the agent did not send" and keeps captures.
    private def self.via_cond(value : String) : {String, Array(DB::Any)}?
      FlowSource::Surface.parse?(value).try { |s| {"(source_surface IS NOT NULL AND source_surface = ?)", [s.token] of DB::Any} }
    end

    # client: selects flows by the client tag their proxy credential named (`Gori::ClientTag`,
    # V55), exactly and case-sensitively — a tag is an identifier the host chose, not text. A value
    # no tag could be compiles to the never-match clause, so a typo reads as "no flows", which is
    # what it is. Untagged flows match no `client:` and every `-client:`.
    private def self.client_cond(value : String) : {String, Array(DB::Any)}?
      return {"0", [] of DB::Any} unless ClientTag.valid?(value)
      {"id IN (SELECT flow_id FROM flow_clients WHERE tag = ?)", [value] of DB::Any}
    end

    # `via:`'s value vocabulary, for both completion backends (`SOURCE_VALUES`' reasoning).
    VIA_VALUES = FlowSource::Surface.values.map(&.token)

    # The closed vocabularies both completion backends offer unchanged, by field, so a new one is
    # one entry here rather than an arm in each pool.
    CLOSED_VALUES = {"scope" => SCOPE_VALUES, "src" => SOURCE_VALUES, "via" => VIA_VALUES}

    # scope: selects flows by the project's SCOPE rules — `scope:in` for the include/exclude
    # boundary, `scope:out` for everything outside it. The same predicate the `s` History lens
    # and `--in-scope` apply, and DELIBERATELY independent of the persisted `s` flag: a filter
    # term is the operator asking a question, not a mode, so `scope:in` must mean the same
    # thing whether the lens happens to be on (see `ScopeLens`, which is built with
    # `Scope#filter(force: true)`).
    #
    # Three ways this term does not compile, and each is a different answer on purpose:
    #
    #   no lens         the surface cannot answer scope at all — DROPPED, and reported
    #                   (`analyze`/`ql_explain`/`strict:`) like a bad numeric.
    #   no scope rules  the project has no scope, so nothing is in scope: BOTH spellings
    #                   compile to the never-match clause. Not the complement — `scope:out`
    #                   as `NOT (0)` would mean EVERY flow, which is how
    #                   `history delete -q scope:out --yes` would empty an unconfigured
    #                   project past every guard (`reject_empty?` sees `NOT (0)`, not `1`).
    #                   A question about a scope that does not exist is not asked.
    #   another value   `scope:yes` is dropped rather than guessed, like `proto:zzz`.
    #
    # The never-match is a LEAF, so `-scope:in` on an unconfigured project still matches
    # everything — the same asymmetry a dropped term has (`REFERENCE` states it), and the
    # reason `ql_explain` and the delete guard say "no scope rules are configured" out loud
    # instead of leaving it to be inferred from an empty result.
    private def self.scope_cond(value : String, scope : ScopeLens?) : {String, Array(DB::Any)}?
      return nil unless scope
      never = {"0", [] of DB::Any}
      case value.downcase
      when "in"  then (pred = scope.predicate) ? {pred.sql, pred.args} : never
      when "out" then (pred = scope.predicate) ? {"NOT (#{pred.sql})", pred.args} : never
      end
    end

    # cache: classifies a flow by what its RESPONSE HEADERS say about caching —
    # `cache:hit` (served from a shared cache: a positive `Age`, `X-Cache: HIT`, a served-from
    # `CF-Cache-Status`), `cache:miss` (a cache saw it but went to origin), `cache:dynamic`
    # (declared uncacheable), `cache:none` (no cache headers). See `Gori::CacheStatus` for the
    # exact rules — this term is that classifier run in SQL via the `gori_cache_status` UDF over
    # `response_head`, so History's `cache:` and `cache:hit` cannot disagree about a row.
    #
    # Computed ON READ (no stored column, #1247): the UDF reads the head BLOB only for a query
    # that names this field, exactly as `body~`/`header~` read blobs only when used — so `cache:`
    # is the one place that cost is paid, and a plain `host:`/`status:` listing never touches it.
    #
    # An unrecognised value drops the term rather than guessing, same as a bad proto:/status:.
    # `cache:none` is a real, queryable value (find the flows with no cache headers), NOT a way
    # to spell "drop the term".
    private def self.cache_cond(value : String) : {String, Array(DB::Any)}?
      token = value.strip.downcase
      return nil unless CacheStatus::VALUES.includes?(token)
      # A Pending flow has a NULL `response_head`; the UDF answers `none` for it, so
      # `cache:none` correctly KEEPS it and `cache:hit` correctly drops it.
      {"gori_cache_status(response_head) = ?", [token] of DB::Any}
    end

    # Does `query` name the `scope:` field — as a field this module will really COMPILE? Asked by
    # every surface that must say something about a scope term it cannot fully honour:
    # `ql_explain`'s warning, the `history delete` refusal, `Colormarker`'s decision to re-read
    # the lens and its author note, HistoryView's empty-list note.
    #
    # `!u.regex` is load-bearing. `scope` is not in `REGEX_FIELDS`, so `scope~in` is DROPPED by
    # `regex_cond` (the same road `size~1` takes — reported under `analyze`'s `ignored`) and
    # names no scope predicate at all — counting it would make every one of those surfaces speak
    # about a term that is not there: a note claiming a dead rule follows the scope rules, a
    # warning about a project's missing scope on a query that never asked, a refused delete, and
    # a poll tick re-reading `scope_rules` for a rule that never consults the lens.
    #
    # `InterceptFilter.unsupported_fields` deliberately does NOT filter that way: that backend
    # refuses the NAME, before the operator split, so `scope~in` is a refused term there.
    def self.uses_scope?(query : String) : Bool
      fields_used(query).any? { |u| u.name == "scope" && !u.regex }
    end

    # proto: classifies a flow by application protocol —
    # WS is the h1 101 upgrade handshake OR an accepted RFC 8441 extended CONNECT, gRPC is read
    # off EITHER side's Content-Type, SSE off the response's, and http is everything else.
    # Mirrors Gori::Proto.classify (the
    # render-side source of truth). The LIKE patterns are constant literals (no user
    # data), so they are inlined; the gRPC/SSE clauses carry an explicit NOT-NULL
    # guard so `http` can negate them NULL-safely — a pending/typeless flow (NULL
    # content_type) counts as http, and `-proto:grpc` correctly keeps it. An
    # unknown value (proto:foo) drops the term, like a bad status: (never matches
    # all). `websocket` is an alias for `ws`, and `wss`/`grpcs`/`sses`/`https` add the
    # transport the operator named — the spellings the PROTO column prints.
    # BOTH sides: gRPC is a content type the request sends too, and a call answered with a
    # proxy's `text/html` 502 — or not answered at all — is still a gRPC call. Matches
    # `Proto.classify`'s own two-sided test; `request_content_type` is NULL on a row captured
    # before the V14 column, which the NOT-NULL guard makes a clean no-match (so `-proto:grpc`
    # keeps it, as it always did).
    # The trims name every ASCII whitespace byte: SQLite strips only spaces by default, while
    # `Proto.grpc?` (`lstrip`) and `MediaType.essence` (`strip`) also strip a tab — so
    # `text/event-stream\t; charset=utf-8` was SSE in the PROTO column and missed by `proto:sse`.
    private SPACE_BYTES = "char(9, 10, 11, 12, 13, 32)"
    # A Connect stream (`application/connect+…`, #1632) is in the gRPC family, as in `Proto.grpc?`.
    # No `lower()`: `LIKE` already folds ASCII case (`case_sensitive_like` stays off), and
    # SQLite's `lower()` folds only ASCII too, so the call changed nothing but the per-row cost.
    GRPC_SQL = "((content_type IS NOT NULL AND (ltrim(content_type, #{SPACE_BYTES}) LIKE 'application/grpc%' OR " \
               "ltrim(content_type, #{SPACE_BYTES}) LIKE 'application/connect+%')) OR " \
               "(request_content_type IS NOT NULL AND (ltrim(request_content_type, #{SPACE_BYTES}) LIKE 'application/grpc%' OR " \
               "ltrim(request_content_type, #{SPACE_BYTES}) LIKE 'application/connect+%')))"
    SSE_SQL = "(content_type IS NOT NULL AND " \
              "lower(trim(substr(content_type, 1, instr(content_type || ';', ';') - 1), #{SPACE_BYTES})) = 'text/event-stream')"
    # BOTH transports, because a WebSocket is one protocol and used to be two answers here: an
    # RFC 8441 socket is `CONNECT` answered `200`, so `status = 101` alone silently omitted
    # every h2 one from the filter an operator reaches for to find sockets. The `connect_protocol`
    # column (V16) holds the `:protocol` token verbatim, so `= 'websocket'` is an EQUALITY on a
    # token and not a LIKE over a head — `connect-udp`/`connect-ip` are extended CONNECTs that
    # are not RFC 6455 framing and must not match. 2xx is required for the same reason the h1
    # half requires the 101; see `Proto.websocket_connect?`, which this mirrors exactly.
    # Every leaf carries an IS NOT NULL guard so the whole term is 0/1 rather than NULL on a
    # pending flow, which is what lets `http` below negate it NULL-safely.
    #
    # The 2xx range is `+status` for the reason `status_cond` gives: indexed, it made the whole
    # OR a MULTI-INDEX read of every 2xx row plus a sort.
    WS_SQL = "((status IS NOT NULL AND status = 101) OR " \
             "(status IS NOT NULL AND +status >= 200 AND +status < 300 AND " \
             "connect_protocol IS NOT NULL AND lower(connect_protocol) = 'websocket'))"

    # `proto:h1|h2|h3` (#825): the version in the request's own head, which is what the
    # `http_version` column keeps. gori writes that token for a flow it relayed over HTTP/2 or
    # HTTP/3, so for captured traffic it is the transport; `h1` is everything else, because an
    # HTTP/1 client's version token is its payload (`HTTP/1.0`, or anything it typed).
    private VERSION_SQL = {
      Proto::Version::H1 => "http_version NOT IN ('HTTP/2', 'HTTP/3')",
      Proto::Version::H2 => "http_version = 'HTTP/2'",
      Proto::Version::H3 => "http_version = 'HTTP/3'",
    }

    private def self.proto_cond(value : String) : {String, Array(DB::Any)}?
      if version = Proto::Version.parse?(value)
        return {VERSION_SQL[version], [] of DB::Any}
      end
      # The TLS spellings the History PROTO column prints (`WSS`/`GRPCS`/`SSES`/`HTTPS`) are
      # accepted and mean what the column means: the application protocol AND the transport.
      # Without the second half `proto:wss` would quietly return the cleartext rows too —
      # the exact signal the column was changed to stop dropping.
      base, secure = Proto.split_transport(value)
      no_args = [] of DB::Any
      sql = case Proto::Kind.parse?(base)
            in Proto::Kind::Ws   then WS_SQL
            in Proto::Kind::Grpc then GRPC_SQL
            in Proto::Kind::Sse  then SSE_SQL
            in Proto::Kind::Http then "NOT #{WS_SQL} AND NOT #{GRPC_SQL} AND NOT #{SSE_SQL}"
            in nil               then return nil
            end
      secure.nil? ? {sql, no_args} : {"(#{sql}) AND scheme = 'https'", no_args}
    end

    # size: → the TOTAL bytes (request + response): the History SIZE column, the CLI row and
    # the JSON `size`; reqsize:/respsize: target a single side. A NULL response_size (pending
    # flow) never matches respsize:, while size:/reqsize: fall back on the request bytes.
    private def self.size_cond(field : String, value : String) : {String, Array(DB::Any)}?
      column = case field
               when "reqsize"  then "request_size"
               when "respsize" then "response_size"
               else                 "(request_size + COALESCE(response_size, 0))"
               end
      numeric_cond(column, value)
    end

    # Body search uses the trigram FTS index over request/response body text —
    # case-insensitive SUBSTRING matching (so `body:token` still finds "mytokenvalue"),
    # indexed instead of scanning every BLOB. NOT the same result set as the old LIKE
    # scan, and `REFERENCE` now says so: the index covers only the first
    # `Store::FTS_INDEX_MAX` bytes per side and skips binary/compressed bodies, so
    # `body:` can miss content `body~` finds. The value is passed as a quoted FTS phrase (embedded
    # quotes doubled) so arbitrary characters can't form FTS operator syntax. A
    # bodyless flow has an empty FTS row, so it never matches and `-body:x`
    # correctly KEEPS it. The trigram index needs >=3 characters, so shorter
    # values take the index-free spelling below instead — the same NUL-transparent,
    # NULL-guarded literal REGEXP `fts:`-off `body:` takes, so the needle's LENGTH never
    # changes what `body:` means.
    # The body columns a `side` selects — both, or one. Named because `body_cond`,
    # `body_literal_cond` and `body_regex_cond` each build their own clause and must not be able
    # to disagree about what `resp.` means.
    private def self.body_columns(side : Symbol?) : Array(String)
      case side
      when :req  then ["request_body"]
      when :resp then ["response_body"]
      else            ["request_body", "response_body"]
      end
    end

    private def self.head_columns(side : Symbol?) : Array(String)
      case side
      when :req  then ["request_head"]
      when :resp then ["response_head"]
      else            ["request_head", "response_head"]
      end
    end

    # The `flows_fts` column for one side. The index is `fts5(req, resp, …)` — the two sides were
    # stored apart from the start (see `store/schema.cr`), so a side-scoped `body:` is a column
    # filter on an index that already exists, not a new one.
    private def self.fts_column(side : Symbol) : String
      side == :req ? "req" : "resp"
    end

    # The trigram tokenizer's floor: `flows_fts MATCH` cannot answer a needle shorter than this.
    FTS_MIN_CHARS = 3

    # :nodoc: — internal, but NOT private: `ProjectSearch` reads other projects' databases over
    # a raw read-only handle and has to spell `body:`'s needle folding and its FTS term exactly
    # as this module does, or the picker's cross-project search and History would disagree
    # about what a needle matches (#1229). NUL and the other control characters go: neither
    # the FTS phrase nor a LIKE pattern can carry them safely.
    def self.strip_controls(value : String) : String
      value.chars.reject(&.control?).join
    end

    # :nodoc: — the indexed half of `body:`, for the same caller as `strip_controls`. nil when
    # the needle (after the strip) is under `FTS_MIN_CHARS`, which the index cannot answer; the
    # caller decides what a short needle means instead. The value is a quoted FTS phrase with
    # its embedded quotes doubled — a contiguous-substring match that no character in it can
    # turn into FTS operator syntax, and still a single bound `?`.
    def self.fts_cond(value : String, side : Symbol? = nil) : {String, Array(DB::Any)}?
      value = strip_controls(value)
      return nil if value.size < FTS_MIN_CHARS
      phrase = %("#{value.gsub('"', "\"\"")}") # quoted phrase → contiguous substring match
      # An FTS5 COLUMN FILTER (`resp : "phrase"`) narrows the match to one indexed column. The
      # column name is this module's own constant, never user input — the value stays inside the
      # quoted phrase whose embedded quotes were doubled just above — so the term is still not an
      # injection surface, and it stays a single bound `?`.
      phrase = "#{fts_column(side)} : #{phrase}" if side
      {FTS_MATCH_SQL, [phrase] of DB::Any}
    end

    # What `fts_cond` compiles to; `fts_driver` recognises a term by it.
    FTS_MATCH_SQL = "id IN (SELECT rowid FROM flows_fts WHERE flows_fts MATCH ?)"

    private def self.body_cond(value : String, fts : Bool = true,
                               body_max : Int32? = nil, side : Symbol? = nil) : {String, Array(DB::Any)}?
      # A control character (NUL, a quoted tab) drops the term, and `analyze` reports it: the FTS
      # phrase cannot carry one, and STRIPPING it searched a different needle than the one
      # typed (`a<TAB>b` found `ab`). A value made only of control bytes used to strip to "",
      # which `like("")` made `'%%'` — every flow with a body — so this keeps that case dropped.
      return nil if value.each_char.any?(&.control?)
      # Under the trigram minimum the FTS index cannot answer — but the term is still a
      # literal substring search, and `body_literal_cond` IS that search: NUL-transparent
      # (SafeRegexp reads the haystack by its true byte length, so a body of
      # `head\0NULNEEDLE tail` is not invisible to `body:nu` the way a BLOB→TEXT `LIKE`
      # made it) and NULL-guarded, so `-body:x` still keeps a bodyless flow.
      #
      # This used to be spelled as `instr` over every ASCII case permutation of the needle,
      # because `instr` is case-SENSITIVE and `body:` promises case-insensitive matching.
      # That cost up to four permutations x two body columns = EIGHT full-BLOB scans per row
      # where one now suffices, and it folded case by a DIFFERENT rule than every longer
      # needle used — `body:s` and `body:sql` disagreeing about `ſ` for no reason an operator
      # could see. One spelling for every needle length, and the shorter needle can no longer
      # match fewer rows than the longer one.
      return body_literal_cond(value, body_max, side) unless fts && (indexed = fts_cond(value, side))
      indexed
    end

    # The index-free spelling of `body:` (see `parse`'s `fts:`): `body~` with the needle escaped
    # down to a literal, which makes "`body:` here means `body~` with a literal needle" exactly
    # true rather than approximately so — one clause, one set of NULL guards, one scan.
    #
    # NOT `CAST(… AS TEXT) LIKE '%needle%'`, which is the obvious spelling and the wrong one:
    # SQLite's own text conversion stops at the first embedded NUL, while `body~` runs through
    # `Gori::SafeRegexp`, which reads the haystack by its true `value_bytes` length precisely so
    # a body mixing binary and text is scanned whole. LIKE would have made `body:token` silently
    # miss what `body~token` finds — in a tool whose targets deliberately put NULs in bodies, and
    # in exactly the direction `body_cond`'s short-needle branch above already refused to fail.
    private def self.body_literal_cond(value : String, body_max : Int32? = nil,
                                       side : Symbol? = nil) : {String, Array(DB::Any)}
      # A control character drops the term in `body_cond` before this runs, so the escaped literal
      # can never carry a NUL of its own. `(?i)` because `body:` promises case-insensitive
      # matching where `body~` is case-SENSITIVE by default.
      body_regex_cond("(?i)#{Regex.escape(value)}", body_max, side)
    end

    # `rpc:`: a flow whose request body is a JSON-RPC call naming that method — a PREFIX, so
    # `rpc:tools/` is every MCP tool method. `body~` over the request with the needle escaped, so
    # it shares that term's case and NUL rules and its limit: a compressed body is not read. No
    # capture-time parse and no migration (P6); it costs only in a query that uses it.
    #
    # The body must also say `"jsonrpc":"2.0"`, the line `JsonRpc` draws, so a REST body with a
    # `method` key does not match. A `/` matches JSON's `\/` too (PHP's default). A `"method"` key
    # nested in params still matches: no JSON parse here.
    private def self.rpc_cond(value : String, body_max : Int32?) : SqlTerm?
      return nil if value.each_char.any?(&.control?)
      needle = value.split('/').join(%q(\\?/)) { |part| Regex.escape(part) }
      method, margs = body_regex_cond(%q("method"\s*:\s*") + needle, body_max, :req)
      version, vargs = body_regex_cond(%q("jsonrpc"\s*:\s*"2\.0"), body_max, :req)
      {"(#{method} AND #{version})", margs + vargs}
    end

    # `llm:`: a flow whose request body has the shape `LlmCall.from_flow` reads — a `"model"`
    # string beside `"messages"` or `"input"` — built like `rpc:` above: `body~` over the request,
    # no capture-time parse, no migration (P6). A flag (`flag?`, so `llm:on` means what `stub:on`
    # does) asks for the shape alone; any other value is a case-insensitive substring of the
    # model name, so `llm:claude` also finds a gateway's `anthropic/claude-…`.
    #
    # Wider than the pane in one place: `LlmCall` reads the REPLY to tell an embeddings request
    # (`model` + `input`) from a Responses call, and this does not — a gzip reply would hide a real
    # call from a finder, which is the worse miss.
    private def self.llm_cond(value : String, body_max : Int32?) : SqlTerm?
      return nil if value.each_char.any?(&.control?)
      flag = flag?(value)
      needle = flag.nil? ? "(?i:[^\"]*#{value.split('/').join(%q(\\?/)) { |part| Regex.escape(part) }})" : ""
      model, margs = body_regex_cond(%q("model"\s*:\s*") + needle, body_max, :req)
      shape, sargs = body_regex_cond(%q("(?:messages|input)"\s*:), body_max, :req)
      {"#{flag == false ? "NOT " : ""}(#{model} AND #{shape})", margs + sargs}
    end

    # `ws:` / `ws~`: a flow whose WebSocket transcript holds a matching MESSAGE. A subquery over
    # `ws_messages`, with no index (P6): `flows_fts` indexing was moved off the capture commit
    # because trigram tokenization was the dominant capture cost (Store V4), and a busy socket
    # writes far more rows than a page does. The term costs only at query time, and only in a
    # query that uses it. If a measured scan ever proves too slow, the upgrade is a contentless
    # trigram FTS over `ws_messages` fed by a dirty flag like V4, in a NEW migration.
    #
    # Repeater-tab rows carry `flow_id = 0`, so they never join a flow.
    #
    # A CORRELATED `EXISTS`, not `id IN (SELECT flow_id …)`: the IN-list is built over every
    # message in the project before the outer ids are consulted, so a colour rule painting three
    # visible rows (`Store#ids_matching`) regexed the whole table per frame. Correlated, each flow
    # is one `idx_ws_messages_flow` probe and History's `LIMIT` can stop early. `flows.id`, never a
    # bare `id`, which inside the subquery would bind to `ws_messages.id`.
    #
    # `body_max` (a colour rule, re-asked on every frame a chatty socket adds) reads only the
    # first WS_SCAN_MESSAGES messages, each to `body_max` bytes: a 20k-message transcript cost
    # ~30 ms per frame on the render path. A match past that bound is missed, as for `body:`.
    private def self.ws_cond(value : String, regex : Bool, body_max : Int32? = nil) : SqlTerm?
      return nil unless msg = ws_message_cond(value, regex)
      cond, args = msg
      return {"EXISTS (SELECT 1 FROM ws_messages WHERE ws_messages.flow_id = flows.id AND #{cond})", args} unless body_max
      {"EXISTS (SELECT 1 FROM (SELECT opcode, substr(payload, 1, #{body_max.to_i}) AS payload FROM ws_messages " \
       "WHERE ws_messages.flow_id = flows.id ORDER BY ws_messages.id LIMIT #{WS_SCAN_MESSAGES}) WHERE #{cond})", args}
    end

    WS_SCAN_MESSAGES = 64

    # The per-MESSAGE predicate behind `ws:`/`ws~`, over a `ws_messages` row — public because a
    # surface narrowing ONE flow's transcript (`Store#ws_messages(match:)`: History's MESSAGES
    # pane, MCP `get_flow ws_query`, `gori run show --ws-match`) must match exactly what the QL
    # term matched, not a re-derivation of it. nil when the value cannot be searched: empty, a
    # control character in a literal (dropped, as `body:` drops one), or a regex that does not
    # compile (the QL term turns that into a never-match before it reaches here).
    #
    # The literal form is built as `body_literal_cond` builds it — `(?i)` + an escaped needle
    # through the same REGEXP — so `ws:` and `ws~` share one clause, one case rule and one NUL
    # rule: `Gori::SafeRegexp` reads the haystack by its true byte length, so a NUL before the
    # needle does not hide it the way a `CAST … LIKE` would.
    #
    # TEXT and BINARY payloads are both searched as raw bytes (P7: a binary frame carrying
    # ASCII is still a hit). Control frames (ping/pong/close) are not messages and are left
    # out. A row opening with `Proxy::WS::NOTICE_PREFIX` (`[gori] `) is gori's own prose
    # ABOUT the socket, not traffic, and is left out too.
    def self.ws_message_cond(value : String, regex : Bool) : SqlTerm?
      return nil if value.empty?
      if regex
        return nil unless valid_regex?(value)
      else
        return nil if value.each_char.any?(&.control?)
        value = "(?i)#{Regex.escape(value)}"
      end
      {"(opcode IN (#{Proxy::WS::OP_TEXT}, #{Proxy::WS::OP_BIN}) " \
       "AND substr(payload, 1, #{Proxy::WS::NOTICE_PREFIX.bytesize}) <> ? AND CAST(payload AS TEXT) REGEXP ?)",
       [Proxy::WS::NOTICE_PREFIX.to_slice, value] of DB::Any}
    end

    # Why `ws_match` refused a value — the one sentence both surfaces that take one print.
    WS_MATCH_REFUSED = "is not a usable ws term — it is empty, holds a control character, or is an invalid regex"

    # A surface's one-transcript match spelled as a QL `ws` term: `ws~regex`, `ws:needle`, or a
    # bare needle (read as `ws:`). The field name folds case and one pair of surrounding double
    # quotes is dropped, as the QL grammar reads `WS:"two words"`. nil exactly when
    # `ws_message_cond` refuses the value.
    def self.ws_match(spec : String) : SqlTerm?
      head = spec[0, 3].downcase
      regex = head == "ws~"
      value = regex || head == "ws:" ? spec[3..] : spec
      value = value[1...-1] if value.size >= 2 && value.starts_with?('"') && value.ends_with?('"')
      ws_message_cond(value, regex)
    end

    # Split a leading comparison operator (<= >= < > =, default =) off a value. Shared
    # by status:, size:, dur: so the operator parsing lives in exactly one place.
    private def self.split_op(value : String) : {String, String}
      {"<=", ">=", "<", ">", "="}.each do |o|
        return {o, value[o.size..]} if value.starts_with?(o)
      end
      {"=", value}
    end

    private def self.status_cond(value : String) : {String, Array(DB::Any)}?
      op, rest = split_op(value)

      # status class: 2xx / 4xx / 5xx — honour any comparison operator against the
      # class bounds (e.g. status:>=5xx → status >= 500; bare status:4xx → 400-499).
      # The two-sided class range is spelled `+status` — the unary plus is a no-op on the
      # value but takes the term away from `idx_flows_status`. Given a bounded range on that
      # index the planner reads every matching row off the table and sorts them (`status:2xx`
      # is most of a project) instead of walking `idx_flows_list` newest-first and stopping at
      # the page: 889 ms -> 0.57 ms for `status:2xx` at 200k flows. A one-sided range it
      # already declines, and an equality stays on the index, which is right for it.
      # Case-insensitive, because `InterceptFilter` (the same predicate over a live message) folds
      # the value before its class test, so `status:5XX` painted a colour rule's row while the
      # History query for the same string was silently dropped — one string, two answers.
      rest = rest.downcase
      if rest.size == 3 && rest[1] == 'x' && rest[2] == 'x' && rest[0].ascii_number?
        base = rest[0].to_i * 100
        case op
        when ">=" then return {"status >= ?", [base] of DB::Any}
        when ">"  then return {"status >= ?", [base + 100] of DB::Any}
        when "<=" then return {"status < ?", [base + 100] of DB::Any}
        when "<"  then return {"status < ?", [base] of DB::Any}
        else           return {"(+status >= ? AND +status < ?)", [base, base + 100] of DB::Any}
        end
      end

      n = rest.to_i?
      return nil unless n
      {"status #{op} ?", [n] of DB::Any}
    end

    # `port:` — the server port every row carries, so two services on one host can be told apart
    # (`host:` is the hostname alone). An integer with `status:`'s comparison forms, minus the
    # class shorthand a port has no use for; a non-number drops the term, like a bad status:.
    private def self.port_cond(value : String) : {String, Array(DB::Any)}?
      op, rest = split_op(value)
      n = rest.to_i?
      n ? {"port #{op} ?", [n] of DB::Any} : nil
    end

    # Numeric comparison on an INTEGER column/expression. `size:` uses the total
    # (request_size + COALESCE(response_size, 0)) so it matches the History SIZE column and
    # the CLI/JSON `size`; `reqsize:`/`respsize:` target one side. A NULL column (e.g. respsize:
    # on a pending flow) never satisfies `col <op> ?`, so such rows fall out of both
    # the positive and negated form. Non-numeric values yield nil (the term is
    # dropped, like a bad status:).
    private def self.numeric_cond(column : String, value : String) : {String, Array(DB::Any)}?
      op, rest = split_op(value)
      scale = 1.0
      lower_rest = rest.downcase
      if lower_rest.ends_with?("kb")
        rest = rest[0...-2]
        scale = 1024.0
      elsif lower_rest.ends_with?('k')
        rest = rest[0...-1]
        scale = 1024.0
      elsif lower_rest.ends_with?("mb")
        rest = rest[0...-2]
        scale = 1024.0 * 1024.0
      elsif lower_rest.ends_with?('m')
        rest = rest[0...-1]
        scale = 1024.0 * 1024.0
      elsif lower_rest.ends_with?("gb")
        rest = rest[0...-2]
        scale = 1024.0 * 1024.0 * 1024.0
      elsif lower_rest.ends_with?('g')
        rest = rest[0...-1]
        scale = 1024.0 * 1024.0 * 1024.0
      elsif lower_rest.ends_with?('b')
        rest = rest[0...-1]
      end
      n = rest.to_f?
      return nil unless n && n.finite?
      bytes = (n * scale).round
      return nil unless bytes.abs < 9.0e18
      {"#{column} #{op} ?", [bytes.to_i64] of DB::Any}
    end

    # dur: is milliseconds (how latency reads), compared against the microsecond
    # `duration_us`. A trailing `ms` (×1000) or `s` (×1_000_000) overrides the default
    # ms scale; the magnitude is parsed as a float so `dur:>1.5s` works. NULL duration
    # (no response yet) never matches, same as size:.
    private def self.duration_cond(value : String, column : String = "duration_us") : {String, Array(DB::Any)}?
      op, rest = split_op(value)
      scale_us = 1000.0 # ms → µs (default)
      # Match the unit suffix case-insensitively, mirroring numeric_cond's kb/mb/… handling,
      # so `dur:>2S` / `dur:>=500MS` parse like their lowercase forms instead of silently
      # dropping the term (the numeric part carries no letters, so stripping from `rest`
      # keeps `to_f?` happy).
      lower_rest = rest.downcase
      if lower_rest.ends_with?("ms")
        rest = rest[0...-2]
      elsif lower_rest.ends_with?('s')
        rest = rest[0...-1]
        scale_us = 1_000_000.0
      end
      n = rest.to_f?
      return nil unless n && n.finite?
      us = (n * scale_us).round
      # Drop an absurd magnitude rather than let Float#to_i64 raise OverflowError out of
      # QL.parse (a crash on a single TUI keystroke); size: drops the same way via
      # to_i64?. 9e18 is safely inside Int64 and astronomically beyond any real latency.
      return nil unless us.abs < 9.0e18
      {"#{column} #{op} ?", [us.to_i64] of DB::Any}
    end

    # header: substring-matches the raw request/response head bytes (request line /
    # status line + header lines), case-insensitively — same shape as body:. It scans
    # the whole head, so it also sees the request/status line (rare false hit; fine).
    # request_head is NOT NULL; response_head is guarded so a response-less flow
    # contributes no match (and `-header:x` correctly keeps it).
    #
    # BYTE-wise, not `CAST(... AS TEXT) LIKE`: SQLite truncates a BLOB→TEXT cast at the
    # first NUL, so a head that stored an embedded NUL (header-injection / smuggling
    # cases — the codec keeps the octets, P7) made every header after the NUL invisible
    # to `header:` while `header~` (SafeRegexp over the full blob) still found it. Same
    # trap `body_cond` already routed around, and the same way: ONE case-insensitive
    # literal REGEXP, which SafeRegexp makes both NUL-transparent and (for a literal)
    # allocation-free. A short needle used to take an `instr` per ASCII case permutation
    # per head column instead — more scans, and a different fold rule at 1-2 characters
    # than at 3, which `body_cond` explains at more length.
    private def self.header_cond(value : String, side : Symbol? = nil) : {String, Array(DB::Any)}?
      return nil if value.each_char.any?(&.control?) # see `body_cond`
      pat = "(?i)#{Regex.escape(value)}"
      return {"0", [] of DB::Any} unless valid_regex?(pat)
      header_regex_cond(pat, side)
    end

    # The `~` operator: case-sensitive regex (SQLite REGEXP, the same shard-provided
    # function Scope's regex rules use, backed by Crystal Regex) over a text field —
    # `REGEX_FIELDS`. A known field outside that list drops the term (reported); a name QL
    # does not have falls back to a literal free-text search of the whole token. An invalid
    # pattern would raise inside the SQLite REGEXP callback, so we validate up front and emit
    # a never-matches clause instead. For case-insensitive matching use an inline (?i) flag.
    private def self.regex_cond(field : String, value : String, term : String,
                                body_max : Int32? = nil) : {String, Array(DB::Any)}?
      # A non-regex field name means `~` wasn't a regex operator here (e.g. `foo~bar`):
      # fall back to a literal free-text search of the WHOLE token. This must happen BEFORE
      # the validity guard — otherwise `foo~[` (an unterminated char class) would compile to
      # the never-match clause instead of free-texting "foo~[".
      # Same alias resolution `field_cond` does, and for the same reason: `res.body~x` must
      # compile like `resp.body~x`, and `invalid_regex_terms` below canonicalises identically so
      # the diagnosis cannot disagree with the compilation about which terms are regex terms.
      field = canonical(field)
      return regex_field_cond(field, value, body_max) if field.in?(REGEX_FIELDS)
      # A name this module ADVERTISES with no `~` behind it — a field QL has (`status~5..`,
      # `size~1`, `scope~in`) or a side prefix it owns on a field that has none
      # (`resp.status~2..`) — is dropped and reported, for `field_cond`'s `resp.status:` reason:
      # free-texting it searched method/host/target for the literal token, matched nothing, and
      # reported the query clean. See `REGEX_FIELDS`. Anything else is not a field at all.
      return nil if advertised_name?(field)
      free_text(term)
    end

    # Is `field` a name QL puts in front of an operator — one it implements, or one wearing a
    # side prefix it owns? The names for which "this term did nothing" has to be SAID rather than
    # left to a free-text search that finds nothing.
    private def self.advertised_name?(field : String) : Bool
      known_field?(field) || side_prefixed?(field)
    end

    # The clause for a `~` term on a field that HAS one. Split out of `regex_cond` so that method
    # stays the three-way ROUTING decision (regex field / owned prefix / free text) and this one
    # stays a flat dispatch: merged, the namespaced arms pushed the pair past the cyclomatic gate
    # CI runs, and the two halves were never one thought anyway.
    private def self.regex_field_cond(field : String, value : String,
                                      body_max : Int32?) : {String, Array(DB::Any)}?
      return nil if value.empty?
      # An invalid pattern would raise inside the SQLite REGEXP callback, so validate up
      # front and emit a never-matches clause instead.
      return {"0", [] of DB::Any} unless valid_regex?(value)
      case field
      when "host"                                then {"host REGEXP ?", [value] of DB::Any}
      when "path"                                then {"#{PATH_EXPR} REGEXP ?", [value] of DB::Any}
      when "url"                                 then {"#{URL_EXPR} REGEXP ?", [value] of DB::Any}
      when "method"                              then {"method REGEXP ?", [value] of DB::Any}
      when "scheme"                              then {"scheme REGEXP ?", [value] of DB::Any}
      when "header", "req.header", "resp.header" then header_regex_cond(value, side_of(field))
      when "ws"                                  then ws_cond(value, regex: true, body_max: body_max)
      else # body, req.body, resp.body — the only names left in REGEX_FIELDS
        body_regex_cond(value, body_max, side_of(field))
      end
    end

    # Does this unknown field wear a side prefix THIS MODULE advertises? The one place the
    # prefix set is tested, so `field_cond` and `regex_cond` cannot start disagreeing about
    # whether `resp.status:` is a reported mistake or a free-text word.
    private def self.side_prefixed?(field : String) : Bool
      SIDES.each_key.any? { |p| field.starts_with?(p) }
    end

    # Which side a canonical field name selects, or nil for the two-sided spelling. Lets the
    # three `header` arms (and the three `body` ones) collapse into one apiece — six near-identical
    # `when`s is how `field_cond` earns a complexity warning for saying nothing new.
    private def self.side_of(field : String) : Symbol?
      SIDES.each { |prefix, side| return side if field.starts_with?(prefix) }
      nil
    end

    # An accepted spelling resolved to the one name the compilers switch on. Shared by
    # `field_cond`, `regex_cond` and `invalid_regex_terms` so an alias cannot be understood by
    # one of them and not the others.
    private def self.canonical(field : String) : String
      FIELD_ALIASES.fetch(field, field)
    end

    # `canonical`, public, for a surface that keeps its OWN help table over these names
    # (`Colormarker::FIELD_HELP`) and must resolve `res.body` the way the compilers do.
    def self.canonical_field(field : String) : String
      canonical(field)
    end

    # NULL-guarded REGEXP over both body columns (a bodyless flow contributes no match,
    # so `-body~x` keeps it — same null-safety as the body: LIKE fallback above).
    private def self.body_regex_cond(value : String, body_max : Int32? = nil,
                                     side : Symbol? = nil) : {String, Array(DB::Any)}
      params = [] of DB::Any
      conds = body_columns(side).map do |col|
        params << value
        "(#{col} IS NOT NULL AND CAST(#{body_col(col, body_max)} AS TEXT) REGEXP ?)"
      end
      {"(#{conds.join(" OR ")})", params}
    end

    # A body column as the caller wants it READ: whole, or its first `body_max` bytes. The
    # NULL guards around it stay on the RAW column — `substr(NULL, …)` is NULL either way, and
    # guarding the raw name keeps the two spellings' null-safety identical (see `parse`).
    #
    # `body_max` is an Int32 this module chose, never a user value, so inlining it cannot be an
    # injection; it is inlined rather than bound because the same constant appears in two
    # clauses and a `?` here would have to interleave with the pattern's own placeholders.
    private def self.body_col(column : String, body_max : Int32?) : String
      body_max ? "substr(#{column}, 1, #{body_max.to_i})" : column
    end

    private def self.header_regex_cond(value : String, side : Symbol? = nil) : {String, Array(DB::Any)}
      params = [] of DB::Any
      conds = head_columns(side).map do |col|
        params << value
        # `request_head` is BLOB NOT NULL, so it needs no guard; `response_head` is nullable and
        # an unguarded REGEXP over NULL yields NULL, which SQLite's three-valued logic EXCLUDES
        # under negation — that is how `-header:x` would silently drop every response-less flow.
        if col == "response_head"
          "(#{col} IS NOT NULL AND CAST(#{col} AS TEXT) REGEXP ?)"
        else
          "CAST(#{col} AS TEXT) REGEXP ?"
        end
      end
      {"(#{conds.join(" OR ")})", params}
    end

    # A pattern must compile or the SQLite REGEXP callback raises (mirrors Scope.valid?).
    private def self.valid_regex?(pattern : String) : Bool
      Regex.new(pattern)
      true
    rescue
      false
    end

    # Same folding rule as `field_cond`'s substring arms — see `contains_cond`.
    private def self.free_text(word : String) : {String, Array(DB::Any)}
      method_sql, method_args = contains_cond("method", word)
      host_sql, host_args = contains_cond("host", word)
      target_sql, target_args = contains_cond("target", word)
      {"(#{method_sql} OR #{host_sql} OR #{target_sql})", method_args + host_args + target_args}
    end

    # Build a LIKE pattern, neutralising the LIKE metacharacters % and _ (and the
    # escape char itself) so a user's literal % / _ matches literally. Pair every
    # use with `ESCAPE '\'` in the SQL. Backslash MUST be escaped first. Public so
    # Scope's string-match rules reuse the one escaper (no second hand-rolled copy).
    # A case-insensitive substring test on `expr`, picking the folding implementation by what
    # the NEEDLE contains.
    #
    # `LIKE` folds the haystack ITSELF: with `case_sensitive_like` at its default OFF (this
    # store never turns it on), SQLite compares through `sqlite3UpperToLower`, the same
    # ASCII-only table its `lower()` uses — so the `lower(col)` this used to wrap the column
    # in was a second fold of an already-folded comparison, paying a per-row `String`
    # allocation inside SQLite for an answer that could not differ. Dropping it is 2.7x on the
    # scanning filters (`host:`/`path:`/`url:`/a bare word, 9.0ms → 3.3ms over 100k flows;
    # bench/history_filter_bench). `like` still folds the NEEDLE with Crystal's full-Unicode
    # `downcase`, which is why the needle side is decided here at all.
    #
    # For a needle carrying a non-ASCII letter the two never meet: a captured `/Überweisung` was
    # unreachable by `path:` in EVERY spelling, and `InterceptFilter` — the in-memory
    # implementation of this same predicate — matched the row while History did not. Those
    # needles go through `gori_ci_contains` (Crystal's `downcase.includes?` as a UDF), which is
    # the same fix `scope.cr` already applies to a `string` rule.
    #
    # An ASCII needle keeps the native LIKE, because the UDF costs a Crystal callback and two
    # String allocations PER ROW and both forms full-scan either way: measured over 100k flows,
    # `host:` answers in 3ms through LIKE and 71ms through the UDF, and History recompiles this
    # filter on every keystroke (P6 — never stall the data path). Every ASCII character folds
    # identically in the two implementations, so the fast path is exact for the needles that
    # take it. The residue it accepts: a haystack character that folds INTO ASCII under Unicode
    # but not under LIKE's ASCII fold (`İ`→`i`, `K`→`k`, `ſ`→`s`) stays unreachable by an
    # ASCII needle. All three columns are NOT NULL, so the arms cannot disagree under `NOT` the
    # way a NULL haystack would (`NOT (NULL)` drops the row, `NOT (0)` keeps it).

    # :nodoc: — internal, but NOT private: `Store#events_recent` narrows the #124 event feed
    # through this same predicate, so the Activity pane's `/` bar and History's `msg:` agree on
    # what "contains" means and the ASCII fast path above is decided in ONE place. The blank
    # line above is load-bearing: Crystal only honours `:nodoc:` as the FIRST line of the
    # comment block attached to the definition, and the rationale above is its own block.
    def self.contains_cond(expr : String, value : String) : {String, Array(DB::Any)}
      return {"gori_ci_contains(#{expr}, ?)", [value] of DB::Any} unless value.ascii_only?
      {"(#{expr}) LIKE ? ESCAPE '\\'", [like(value)] of DB::Any}
    end

    def self.like(value : String) : DB::Any
      "%#{like_escape(value.downcase)}%"
    end

    # Neutralise LIKE metacharacters (% _ \) in `value` WITHOUT the surrounding `%`,
    # for callers that splice it into a larger LIKE pattern (e.g. Scope's `%.<host>`
    # subdomain match). Pair with `ESCAPE '\'`. Caller lowercases if it wants ci.
    def self.like_escape(value : String) : String
      value.gsub('\\', "\\\\").gsub('%', "\\%").gsub('_', "\\_")
    end
  end
end
