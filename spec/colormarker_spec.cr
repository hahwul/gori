require "./spec_helper"
require "compress/gzip"

# The global rule library is process-wide state (Settings), so every example that writes it
# restores what it found — `Colormarker.load` merges it into EVERY project's rule list.
#
# And it is a FILE as much as it is memory: every global CRUD re-reads its own section from
# settings.json before it mutates (`Settings.reload_colormarker_from_disk`, so two gori processes
# cannot mint the same rule id), which makes the suite-wide settings.json under $GORI_HOME shared
# state between examples — one example's rules would be read back by the next one's `add`. So the
# config gets its own home per example too. GORI_HOME rather than `path_override`, because
# `with_unwritable_settings` below makes `save` fail by pointing GORI_HOME at a directory that
# cannot be created, and an override here would take precedence over it.
private def with_globals(&)
  before = Gori::Settings.colormarker_rules
  counter = Gori::Settings.colormarker_next_rule_id
  prev_home = ENV["GORI_HOME"]?
  dir = File.tempname("gori-colormarker-globals")
  Dir.mkdir_p(dir)
  begin
    ENV["GORI_HOME"] = dir
    Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
    Gori::Settings.colormarker_next_rule_id = 1_i64
    yield
  ensure
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    Gori::Settings.colormarker_rules = before
    Gori::Settings.colormarker_next_rule_id = counter
    FileUtils.rm_rf(dir)
  end
end

# A store whose `color_rules` writes ABORT, standing in for the cross-process case the engine
# actually has to survive: a peer holds the write lock past busy_timeout, the batch rolls back
# and `exec_task`/`exec_task_ok` answer 0/false. Reads are untouched — which is why `with_store`
# above cannot stand in for it here: `add`/`update` both `refresh` after the write.
private def trigger_store(&)
  path = File.tempname("gori-colormarker-commit", ".db")
  db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
  Gori::Store::Schema.migrate!(db)
  store = Gori::Store.new(db, nil)
  begin
    yield store, db
  ensure
    # NEVER a bare `store.close` after a raising statement: that is the stmt-poisoning shape
    # whose error fires at connection RELEASE, so a regression would HANG instead of failing.
    close_bounded(store, 20.seconds)
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def close_bounded(store : Gori::Store, span : Time::Span) : Bool
  done = Channel(Nil).new(1)
  spawn do
    store.close
    done.send(nil)
  end
  select
  when done.receive
    true
  when timeout(span)
    false
  end
end

# `Settings.save` refusing every write, reached without any lock contention and without
# touching Settings' in-memory state: a config dir that cannot be created because its parent
# is a file — refused for root and on Windows too, where a mode bit is not.
private def with_unwritable_settings(&)
  jail = File.tempname("gori-colormarker-settings")
  File.write(jail, "")
  dir = File.join(jail, "home") # never created: its parent is a file
  prev_home = ENV["GORI_HOME"]?
  begin
    ENV["GORI_HOME"] = dir
    Gori::Settings.save.should be_false # the lever works
    yield
  ensure
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    FileUtils.rm_rf(jail)
  end
end

# A REAL flow in the store, handed back as the `FlowRow` `match` is asked about. Store-tier
# rules resolve by flow id, so the synthetic `row` below — whose id names no flow — would answer
# "no" for the wrong reason and pin nothing.
private def captured(store, host : String, target : String, *,
                     body : String? = nil, body_bytes : Bytes? = nil,
                     head : String? = nil, status : Int32? = 200) : Gori::Store::FlowRow
  req_head = head || "POST #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n"
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: host, port: 443,
    method: "POST", target: target, http_version: "HTTP/1.1",
    head: req_head.to_slice, body: body_bytes || body.try(&.to_slice), source: Gori::FlowSource::Kind::Proxy))
  if status
    store.update_response(Gori::Store::CapturedResponse.new(
      flow_id: id, status: status, head: "HTTP/1.1 #{status} OK\r\n\r\n".to_slice))
  end
  store.flow_row(id).not_nil!
end

private def row(id : Int64 = 1_i64, method : String = "GET", host : String = "acme.test",
                target : String = "/", scheme : String = "https", status : Int32? = 200,
                content_type : String? = "text/html")
  Gori::Store::FlowRow.new(id, 0_i64, scheme, method, host, 443, target, status, 0_i64,
    Gori::Store::FlowState::Complete, content_type: content_type)
end

# A rule's colour is a LABEL string now (a built-in word or a custom colour's name), so these
# are the strings the engine stores and `mark_color` resolves — not the `MarkerColor` enum.
private RED    = "red"
private BLUE   = "blue"
private YELLOW = "yellow"
private FULL   = Gori::Store::MarkerStyle::Full
private STRIP  = Gori::Store::MarkerStyle::Strip
private GLOBAL = Gori::Store::RuleScope::Global

describe Gori::Colormarker do
  describe "#match" do
    # The single claim that separates a colour rule from a rewrite rule: rewrite rules
    # COMPOSE, colour rules RESOLVE. The loser must contribute NOTHING — not its colour and
    # not its style, which is why the assertion checks both.
    it "resolves the FIRST matching rule and never consults the rest" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("status:5xx", RED, FULL, "first")
          cm.add("host:acme", BLUE, STRIP, "second")

          hit = cm.match(row(status: 500))
          hit.should_not be_nil
          hit.not_nil!.name.should eq("first")
          hit.not_nil!.color.should eq(RED)
          hit.not_nil!.style.should eq(FULL)

          # a row only the second rule matches still resolves
          cm.match(row(status: 200)).not_nil!.name.should eq("second")
        end
      end
    end

    it "applies global rules before project rules" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", BLUE, STRIP, "project rule")
          cm.add("host:acme", RED, FULL, "standing policy", scope: GLOBAL)

          cm.rules.map(&.scope).should eq([GLOBAL, Gori::Store::RuleScope::Project])
          # Both match; the global one wins, because a standing policy outranks a local layer.
          cm.match(row).not_nil!.name.should eq("standing policy")
        end
      end
    end

    it "skips a disabled rule and falls through to the next" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL, "off")
          cm.add("host:acme", BLUE, FULL, "on")
          cm.toggle(cm.rules.first.id).should be_true
          cm.match(row).not_nil!.name.should eq("on")
        end
      end
    end

    it "matches nothing when no rule is enabled" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.active?.should be_false
          cm.match(row).should be_nil
          cm.add("host:acme", RED, FULL)
          cm.active?.should be_true
        end
      end
    end

    # The STORE tier. A `body:` rule used to parse fine and paint nothing — `Subject.payload` is
    # nil for a captured row — so the engine answered "no" for every row and said so only in a
    # note. It now compiles to QL and asks the store, which is the whole point of the tier split.
    it "paints a row whose stored body matches a `body:` term" do
      with_globals do
        with_store do |store|
          hit = captured(store, "acme.test", "/login", body: "username=admin&csrf=SeCrEtToken")
          miss = captured(store, "acme.test", "/about", body: "nothing here")
          cm = Gori::Colormarker.load(store)
          cm.add("body:secrettoken", RED, FULL, "leak") # case-insensitive, like History's body:
          cm.needs_store?.should be_true
          cm.match(hit).not_nil!.name.should eq("leak")
          cm.match(miss).should be_nil
        end
      end
    end

    # Indexing is off-commit and the render path can neither work the backlog off nor wait for
    # it. Nothing here calls `index_pending!`, which is the assertion: the rule must paint the
    # flow that just arrived, not the flow the indexer has caught up to.
    it "matches a body the search index has not reached yet" do
      with_globals do
        with_store do |store|
          fresh = captured(store, "acme.test", "/upload", body: "id=1&token=freshvalue")
          cm = Gori::Colormarker.load(store)
          cm.add("body:freshvalue", RED, FULL, "fresh")
          cm.match(fresh).not_nil!.name.should eq("fresh")
        end
      end
    end

    # `body:` here is `body~` with a literal needle, and `body~` reads the haystack by its true
    # byte length (Gori::SafeRegexp) rather than as a NUL-terminated string. A `CAST(… AS TEXT)
    # LIKE` would pass every other example in this file and fail only this one — silently, on
    # exactly the bodies a proxy for security work is pointed at.
    it "scans a body past an embedded NUL, like body~" do
      with_globals do
        with_store do |store|
          bin = captured(store, "bin.test", "/img", body_bytes: Bytes[0xFF, 0xFE, 0x00, 0x41, 0x42, 0x43])
          cm = Gori::Colormarker.load(store)
          cm.add("body:ABC", RED, FULL, "past-nul")
          cm.match(bin).not_nil!.name.should eq("past-nul")
        end
      end
    end

    # The bound, and it is a real one. A body is capped at CAPTURE by `Settings.capture_max`
    # (2 MiB by default), and resolving a screenful of those uncapped measured ~460 ms — half a
    # second of stall per screen on the render path. So a rule reads the first `BODY_SCAN_MAX`
    # bytes of each side, exactly as `Rules::RULE_PREVIEW_BODY_MAX` bounds the Rewriter preview,
    # and `advise` says so where a rule is written. Pinned in both directions.
    it "scans a bounded prefix of the body, and says where the bound is" do
      with_globals do
        with_store do |store|
          pad = "p" * Gori::Colormarker::BODY_SCAN_MAX
          near = captured(store, "acme.test", "/near", body: "needle-here#{pad}")
          far = captured(store, "acme.test", "/far", body: "#{pad}needle-here")
          cm = Gori::Colormarker.load(store)
          cm.add("body:needle-here", RED, FULL, "leak")
          cm.match(near).not_nil!.name.should eq("leak")
          cm.match(far).should be_nil # past the bound — the documented miss
          Gori::Colormarker.advise("body:needle-here").first
            .should contain("first #{Gori::Colormarker::BODY_SCAN_MAX // 1024} KiB")
          # The same bound applies to the two request-body terms built on `body~` (#1912).
          Gori::Colormarker.advise("llm:true").first.should contain("\"model\" key comes later")
          Gori::Colormarker.advise("rpc:tools/call").size.should eq(1)
        end
      end
    end

    # The OTHER bound, and the one an operator is likeliest to assume away. `body:` here scans
    # the bytes AS STORED, which are the wire bytes: a gzipped response containing "secret" does
    # not contain the literal "secret", so no scan can find it. That is the exact opposite of an
    # EXTRACT rule, which decodes first (`bindings_proxy_extract_spec`: "reaches a token inside a
    # gzipped body") — so the two surfaces genuinely differ here, and only the docs can say it.
    it "does not reach a token inside a gzipped body, unlike an extract rule" do
      with_globals do
        with_store do |store|
          io = IO::Memory.new
          Compress::Gzip::Writer.open(io, &.write("csrf=SeCrEtToken".to_slice))
          zipped = captured(store, "acme.test", "/gz", body_bytes: io.to_slice)
          plain = captured(store, "acme.test", "/plain", body: "csrf=SeCrEtToken")
          cm = Gori::Colormarker.load(store)
          cm.add("body:secrettoken", RED, FULL, "leak")
          cm.match(plain).not_nil!.name.should eq("leak")
          cm.match(zipped).should be_nil
        end
      end
    end

    # The other half of the store tier: the fields History has and a `FlowRow` cannot answer.
    # Every one of these used to be REFUSED at creation as an unknown field.
    it "answers header:, size: and url: terms against the store" do
      with_globals do
        with_store do |store|
          flow = captured(store, "acme.test", "/login", body: "x=1",
            head: "POST /login HTTP/1.1\r\nHost: acme.test\r\nX-Trace: abc123\r\n\r\n")
          other = captured(store, "cdn.test", "/logo.png", body: "y=2")
          cm = Gori::Colormarker.load(store)
          cm.add("header:x-trace", RED, FULL, "traced")
          cm.match(flow).not_nil!.name.should eq("traced")
          cm.match(other).should be_nil
        end
      end
    end

    # A store-tier answer is memoised per {rule, flow}, and a row whose bytes CHANGE has to drop
    # it — the pending row genuinely had no response body to match. History calls `forget` at the
    # same moment it drops its own per-row colour memo.
    it "re-asks a store-tier rule after `forget`" do
      with_globals do
        with_store do |store|
          id = store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
            method: "GET", target: "/slow", http_version: "HTTP/1.1",
            head: "GET /slow HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
          pending = store.flow_row(id).not_nil!
          cm = Gori::Colormarker.load(store)
          cm.add("body:landed", RED, FULL, "late")
          cm.match(pending).should be_nil # no response body yet — a real "no"

          store.update_response(Gori::Store::CapturedResponse.new(
            flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
            body: "it landed here".to_slice))
          settled = store.flow_row(id).not_nil!
          cm.match(settled).should be_nil # still the cached "no"
          cm.forget(id)
          cm.match(settled).not_nil!.name.should eq("late")
        end
      end
    end

    # The tier split is a property of the CONDITION, and the row tier must stay exactly what it
    # was: no store access, and `needs_store?` false so History never even calls `prefetch`.
    it "keeps an addressing-only rule in the row tier" do
      Gori::Colormarker.row_answerable?("host:acme status:5xx -method:GET").should be_true
      Gori::Colormarker.row_answerable?("login").should be_true # bare free text names no field
      Gori::Colormarker.row_answerable?("body:secret").should be_false
      Gori::Colormarker.row_answerable?("ws:secret").should be_false # a row has no transcript
      Gori::Colormarker.row_answerable?("proto:h3").should be_false  # nor an http_version (#825)
      Gori::Colormarker.row_answerable?("proto:http").should be_true
      Gori::Colormarker.row_answerable?("host~^api\\.").should be_false # only QL implements ~
      Gori::Colormarker.row_answerable?("size:>1k").should be_false
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL)
          cm.needs_store?.should be_false
        end
      end
    end

    # --- scope: (#754) ------------------------------------------------------------------------
    # A `scope:` condition MUST land on the store tier, and it does so through an indirection the
    # `ROW_FIELDS` comment says has broken once already: `scope` is absent from
    # `InterceptFilter::FIELDS`, so the subtraction leaves it out. Pinned here so adding it to
    # that list — where it would compile to a never-match Term — cannot silently move a `scope:`
    # rule into a tier that answers false for every row.
    it "routes a scope: condition to the store tier, never the row tier" do
      Gori::Colormarker.row_answerable?("scope:in").should be_false
      Gori::Colormarker.row_answerable?("scope:out").should be_false
      Gori::Colormarker.row_answerable?("host:acme -scope:in").should be_false
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("scope:out", RED, FULL, "leaked")
          cm.needs_store?.should be_true
        end
      end
    end

    # --- cache: (#1247) -----------------------------------------------------------------------
    # A `cache:` condition is read from `response_head`, which the light `FlowRow` projection
    # does not carry, so — like `scope:`/`body:` — it MUST land on the store tier. It stays off
    # the row tier the same structural way: `cache` is absent from `InterceptFilter::FIELDS`, so
    # `ROW_FIELDS`' subtraction leaves it out. Pinned so adding it there (where it would compile
    # to a never-match Term over a row with no head) cannot silently answer false for every row.
    it "routes a cache: condition to the store tier, never the row tier" do
      Gori::Colormarker.row_answerable?("cache:hit").should be_false
      Gori::Colormarker.row_answerable?("cache:none").should be_false
      Gori::Colormarker.row_answerable?("host:acme cache:dynamic").should be_false
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("cache:hit", RED, FULL, "cached")
          cm.needs_store?.should be_true
        end
      end
    end

    # End to end: the lens `compile` threads comes from the STORE, so a rule written before any
    # scope rule exists paints nothing, and starts painting the right rows once the scope is
    # configured and the engine reloads. That reload is what `refresh`'s scope-lens comparison
    # buys — without it an unchanged rule set bails out and the boundary stays whatever it was
    # when the rule was written.
    it "paints by the project's scope, and follows it when the scope rules change" do
      with_globals do
        with_store do |store|
          inside = captured(store, "acme.test", "/x")
          outside = captured(store, "evil.test", "/y")
          cm = Gori::Colormarker.load(store)
          cm.add("scope:out", RED, FULL, "leaked")
          # No scope rules yet: nothing is in scope, so NOTHING is out of it either — the
          # question has no answer, and the alternative (paint every row) is the broaden this
          # engine refuses everywhere else.
          cm.match(inside).should be_nil
          cm.match(outside).should be_nil

          scope = Gori::Scope.load(store)
          # A STRING rule on purpose, not a host one: a string/regex scope rule compiles to the
          # `gori_ci_contains` / REGEXP user function, and the store tier answers through
          # `Store#ids_matching` — a path no scope filter ran on before. A connection without
          # those functions registered fails the QUERY ("no such function"), which
          # `ids_matching` turns into nil, which reads here as "paints nothing".
          scope.add("include", "string", "acme.test/")
          cm.reload
          cm.match(outside).not_nil!.name.should eq("leaked")
          cm.match(inside).should be_nil

          # …and the other direction of the same follow: widening the scope un-paints a row.
          # No `forget` here on purpose: `refresh` drops the whole store-tier memo when it
          # recompiles, and a lens change IS a recompile — so a moved boundary cannot be answered
          # out of the cache the old boundary filled.
          scope.add("include", "regex", "^https://evil\\.test/")
          cm.reload
          cm.match(outside).should be_nil
        end
      end
    end

    # A `proto:` value naming a TRANSPORT is the one spelling the tier split has to refuse. QL
    # accepts `proto:wss` and compiles it, but the ROW tier's one-field-per-leaf
    # `InterceptFilter` cannot express a transport at all — routed there, `proto:wss` painted
    # nothing and `-proto:wss` painted EVERY row.
    it "does not route a transport-suffixed proto: term into the row tier" do
      Gori::Colormarker.row_answerable?("proto:ws").should be_true # the bare kind still is
      Gori::Colormarker.row_answerable?("proto:wss").should be_false
      Gori::Colormarker.row_answerable?("proto:https").should be_false
      Gori::Colormarker.row_answerable?("-proto:grpcs").should be_false
      Gori::Colormarker.row_answerable?("host:acme proto:sses").should be_false
    end

    # The negated half, and the one that fails LOUDLY once the term reaches the store tier:
    # an exclusion that used to paint everything now excludes exactly the class it names.
    it "excludes exactly the rows a negated TLS proto names, and paints the rest" do
      with_globals do
        with_store do |store|
          ws = captured(store, "acme.test", "/", status: 101)
          plain = captured(store, "acme.test", "/", status: 200)
          cm = Gori::Colormarker.load(store)
          cm.add("-proto:wss", RED, FULL).should be_true
          cm.match(ws).should be_nil        # the excluded class
          cm.match(plain).should_not be_nil # everything else still paints
        end
      end
    end

    it "paints a TLS proto rule's rows" do
      with_globals do
        with_store do |store|
          ws = captured(store, "acme.test", "/", status: 101)
          plain = captured(store, "acme.test", "/", status: 200)
          cm = Gori::Colormarker.load(store)
          cm.add("proto:https", RED, FULL).should be_true
          cm.match(plain).should_not be_nil
          cm.match(ws).should be_nil
        end
      end
    end

    # An in-flight row has no status yet. This is the case History's per-row memo has to evict
    # on `:updated`, so the engine half of it is pinned here.
    it "does not match a status rule until the response lands" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("status:>=500", RED, FULL)
          cm.match(row(status: nil)).should be_nil
          cm.match(row(status: 503)).should_not be_nil
        end
      end
    end

    # History's SQL reads a pending row's status as NULL, and NOT NULL is still NULL, so a
    # negated status term drops the row there. The row tier must agree (QL::CAVEATS).
    it "reads a negated status term over a pending row the way History's SQL does" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("-status:404", RED, FULL)
          cm.add("NOT (status:5xx OR host:nope)", BLUE, FULL)
          cm.match(row(status: nil)).should be_nil
          cm.match(row(status: 200)).not_nil!.color.should eq(RED)
          cm.match(row(status: 404)).not_nil!.color.should eq(BLUE)
          # An OR settled by another leaf still holds over the unknown status.
          cm.add("status:404 OR host:acme", RED, FULL)
          cm.match(row(status: nil)).not_nil!.match_filter.should eq("status:404 OR host:acme")

          pending = store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: 1_i64, scheme: "https", host: "acme.test", port: 443, method: "GET",
            target: "/p", http_version: "HTTP/1.1", head: "GET /p HTTP/1.1\r\n\r\n".to_slice,
            body: nil, source: Gori::FlowSource::Kind::Proxy))
          store.search(Gori::QL.parse("-status:404"), 10).map(&.id).should_not contain(pending)
          Gori::Colormarker.preview(store, "-status:404").matched.should eq(0)
        end
      end
    end

    # The Interceptor gates WebSocket subjects behind an explicit un-negated `proto:ws`, because
    # HOLDING a socket carrying tens of messages a second is unrecoverable. PAINTING one is not,
    # so that gate must not be copied over: `host:acme` colours a WS row like any other.
    it "paints a WebSocket row without an explicit proto:ws" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL)
          ws = row(status: 101, content_type: nil)
          cm.match(ws, Gori::Proto::Kind::Ws).should_not be_nil
        end
      end
    end
  end

  describe "validation" do
    # `InterceptFilter.new` never raises, so every refusal has to be made explicitly — and each
    # of these would otherwise fail SILENTLY rather than loudly.
    it "refuses a condition that would paint every row" do
      Gori::Colormarker.unusable_reason("").should eq("enter a condition")
      # a term with an empty value is DROPPED, and an emptied query matches everything
      Gori::Colormarker.unusable_reason("host:").not_nil!.should start_with("`host:` is not a value that field takes")
      Gori::Colormarker.unusable_reason("status:abc").not_nil!.should start_with("`status:abc` is not a value")
      Gori::Colormarker.unusable_reason("host:acme").should be_nil
    end

    # Every one of these was refused as an "unknown field" until the store tier existed. They are
    # History QL fields, which is exactly why an operator reaches for them, and a colour rule now
    # answers all of them.
    it "accepts every field History's filter bar has" do
      Gori::QL::FIELDS.each do |field|
        # A value each field actually ACCEPTS: a term QL drops (`proto:x`) folds the condition to
        # match-all, and being refused for THAT is a different — and correct — answer.
        value = case field
                when "status", "port", "size", "reqsize", "respsize" then "1"
                when "dur", "duration", "ttfb"                       then "1ms"
                when "proto"                                         then "ws"
                when "stub", "rewritten", "static"                   then "true"
                when "scope"                                         then "in"
                when "src"                                           then "repeater"
                when "via"                                           then "mcp"
                when "cache"                                         then "hit"
                else                                                      "x"
                end
        Gori::Colormarker.unusable_reason("#{field}:#{value}").should be_nil
      end
      Gori::Colormarker.unknown_fields("host:a AND size:1 OR dur:2").should be_empty
    end

    # An unknown field still has to be refused, and for the reason it always did: BOTH compilers
    # free-text the whole token, so `hsot:evil.com` becomes a literal substring search over
    # method/host/target and the rule never fires, with no error anywhere.
    it "refuses a field neither compiler implements" do
      reason = Gori::Colormarker.unusable_reason("hsot:evil.com")
      reason.not_nil!.should contain("unknown field `hsot:`")
      Gori::Colormarker.unknown_fields("host:a hsot:b flag:c").should eq(["hsot", "flag"])
      # `~` IS a separator now, so an unknown field is caught on that side too — and a known one
      # is not mistaken for one.
      Gori::Colormarker.unknown_fields("host~x").should be_empty
      Gori::Colormarker.unknown_fields("hsot~x").should eq(["hsot"])
    end

    # QL turns an uncompilable `~` pattern into a never-match clause on purpose: for a QUERY that
    # is an empty result an operator can see. For a RULE it is a colour that never appears, with
    # nothing to look at — so it is refused where it is written instead.
    it "refuses a regex that cannot compile" do
      Gori::Colormarker.unusable_reason("body~[bad").not_nil!.should contain("not a valid regex")
      Gori::Colormarker.unusable_reason("body~[a-z]+").should be_nil
    end

    # `unusable_reason` has no project — and must not need one: whether scope rules EXIST is not
    # a property of the rule (it changes while the rule stands), so the shape is checked under
    # `QL::SCOPE_SHAPE_ONLY`. Passing nothing instead would report `scope:in` as a dropped term
    # and refuse, at every surface, the one field `compile` goes out of its way to answer.
    it "accepts a scope: condition and still refuses a value that field does not take" do
      Gori::Colormarker.unusable_reason("scope:in").should be_nil
      Gori::Colormarker.unusable_reason("scope:out").should be_nil
      Gori::Colormarker.unusable_reason("host:acme -scope:in").should be_nil
      Gori::Colormarker.unknown_fields("scope:in").should be_empty
      # A dropped term BROADENS a standing rule, which is why a query gets to survive this and a
      # rule does not.
      Gori::Colormarker.unusable_reason("host:acme scope:true").not_nil!
        .should contain("not a value that field takes")
      # …and the note an author needs, because both surprising halves are invisible otherwise.
      note = Gori::Colormarker.advise("scope:in").find { |n| n.includes?("scope:") }.not_nil!
      note.should contain("`s` lens")
      note.should contain("nothing is in scope")
      Gori::Colormarker.advise("host:acme").any?(&.includes?("`scope:`")).should be_false
    end

    it "refuses to create a rule with an unusable condition" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("", RED, FULL).should be_false
          cm.add("host:", RED, FULL).should be_false
          cm.rules.should be_empty
        end
      end
    end

    # The parser is deliberately MORE tolerant than creation: `InterceptFilter::EMPTY` matches
    # everything, so an empty condition on disk is a legal (if unwise) "paint every row" rule,
    # and dropping it would delete a rule its author can see in their own file.
    it "preserves an empty condition already on disk" do
      with_globals do
        with_store do |store|
          Gori::Settings.colormarker_rules = [
            Gori::Settings::ColormarkerRule.new(1_i64, true, "everything", "", "red", "full"),
          ]
          cm = Gori::Colormarker.load(store)
          cm.rules.size.should eq(1)
          cm.match(row).not_nil!.name.should eq("everything")
        end
      end
    end
  end

  describe "rule scope" do
    it "keeps project overrides on a global listing and returns project rules in order" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL, scope: GLOBAL)
          cm.toggle(cm.rules.first.id, GLOBAL).should be_true
          cm.add("host:one", BLUE, FULL)
          cm.add("host:two", RED, FULL)
          all = Gori::Colormarker.merged(store)
          globals = Gori::Colormarker.merged(store, scope: GLOBAL)
          globals.should eq(all.select(&.scope.global?))
          globals.first.overridden?.should be_true
          globals.first.enabled?.should be_false
          Gori::Colormarker.merged(store, scope: Gori::Store::RuleScope::Project)
            .should eq(all.select(&.scope.project?))
        end
      end
    end

    it "toggles a global rule per project without touching its default" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL, scope: GLOBAL)
          id = cm.rules.first.id

          cm.toggle(id, GLOBAL).should be_true
          cm.rules.first.enabled?.should be_false
          cm.rules.first.overridden?.should be_true
          # the LIBRARY still says on — only this project disagrees
          Gori::Settings.colormarker_rules.first.enabled.should be_true
          store.colormarker_overrides[id].should be_false

          # Toggling back AGREES with the default, so the override is dropped rather than
          # pinned — this project follows a later change to the default again.
          cm.toggle(id, GLOBAL).should be_true
          cm.rules.first.enabled?.should be_true
          cm.rules.first.overridden?.should be_false
          store.colormarker_overrides.should be_empty
        end
      end
    end

    it "flips the global default for projects that have not overridden it" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL, scope: GLOBAL)
          id = cm.rules.first.id
          cm.toggle_default(id).should be_true
          cm.rules.first.enabled?.should be_false
          cm.rules.first.overridden?.should be_false
          cm.active?.should be_false

          # A project rule has no default to flip — and it takes the SCOPE to know that. Both
          # stores count ids from 1, so this project rule is ALSO #1: a bare-id version would
          # find the global rule instead and flip it in every other project, reporting success.
          cm.add("host:x", BLUE, FULL)
          local = cm.rules.last
          local.scope.project?.should be_true
          local.id.should eq(id) # the collision this guard exists for
          cm.toggle_default(local.id, local.scope).should be_false
          cm.rules.first.enabled?.should be_false # the global default was not touched again
        end
      end
    end

    it "moves a rule between scopes, keeping its fields and its state here" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", BLUE, STRIP, "local")
          rule = cm.rules.first
          cm.set_scope(rule, GLOBAL).should be_true

          store.color_rules.should be_empty
          Gori::Settings.colormarker_rules.size.should eq(1)
          moved = cm.rules.first
          moved.scope.should eq(GLOBAL)
          moved.name.should eq("local")
          moved.color.should eq(BLUE)
          moved.style.should eq(STRIP)
          # the same scope is not a move
          cm.set_scope(moved, GLOBAL).should be_false
        end
      end
    end

    it "drops this project's override when the global rule is deleted" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL, scope: GLOBAL)
          id = cm.rules.first.id
          cm.toggle(id, GLOBAL).should be_true
          store.colormarker_overrides.should_not be_empty

          cm.remove(id, GLOBAL).should be_true
          store.colormarker_overrides.should be_empty
        end
      end
    end

    # Order is the rule set's MEANING here, not a tiebreak — so the assertion is not "the list
    # reordered" but "a different rule now paints the row".
    it "reorders within a scope, changing which rule wins" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL, "first")
          cm.add("host:acme", BLUE, FULL, "second")
          cm.match(row).not_nil!.name.should eq("first")

          second = cm.rules.last
          cm.move(second.id, -1).should be_true
          cm.match(row).not_nil!.name.should eq("second")
          # an edge of its own block does not move
          cm.move(second.id, -1).should be_false
        end
      end
    end

    # `Store#move_color_rule` returned Nil, so `gori run colormarker move` and MCP
    # `move_color_rule` printed a successful reorder for a rolled-back write while their GLOBAL
    # branches reported PROJECT_BUSY — i.e. told the operator a different rule paints the row
    # than actually does. It answers whether the write COMMITTED now, and false also covers
    # "nothing moved", which is what both surfaces already had to distinguish.
    it "answers whether the project reorder actually landed" do
      with_store do |store|
        a = store.insert_color_rule("host:a", "red", FULL, "a")
        b = store.insert_color_rule("host:b", "blue", FULL, "b")
        store.move_color_rule(b, -1).should be_true
        store.color_rules.map(&.name).should eq(["b", "a"])
        # an edge of the list and an id that is not there both mean "nothing moved"
        store.move_color_rule(b, -1).should be_false
        store.move_color_rule(a, 1).should be_false
        store.move_color_rule(a + b + 99, -1).should be_false
      end
    end

    it "never reorders across the scope boundary" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:a", RED, FULL, scope: GLOBAL)
          cm.add("host:b", BLUE, FULL)
          # the only global rule cannot move down into the project block
          cm.move(cm.rules.first.id, 1, GLOBAL).should be_false
          cm.rules.map(&.scope).should eq([GLOBAL, Gori::Store::RuleScope::Project])
        end
      end
    end
  end

  # The same "did this COMMIT" class `#move` above carries, on the two mutations that create and
  # edit a rule — in BOTH scopes, because each has its own writer and its own way to fail.
  describe "write-commit reporting" do
    it "answers false when the PROJECT insert did not commit" do
      with_globals do
        trigger_store do |store, db|
          db.exec("CREATE TRIGGER color_rules_no_insert BEFORE INSERT ON color_rules " \
                  "BEGIN SELECT RAISE(ABORT, 'busy'); END")
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL).should be_false
          cm.rules.should be_empty
        end
      end
    end

    it "answers false when the PROJECT update did not commit" do
      with_globals do
        trigger_store do |store, db|
          id = store.insert_color_rule("host:acme", RED, FULL)
          id.should_not eq(0)
          db.exec("CREATE TRIGGER color_rules_no_update BEFORE UPDATE ON color_rules " \
                  "BEGIN SELECT RAISE(ABORT, 'busy'); END")
          cm = Gori::Colormarker.load(store)
          cm.update(id, "host:other", RED, FULL).should be_false
          cm.rules.map(&.match_filter).should eq(["host:acme"]) # the row is untouched
        end
      end
    end

    # The answer is not the only thing that has to be right: `add_colormarker_rule` mutates
    # `colormarker_rules` before it asks `save`, and `add` refreshes unconditionally, so a rule
    # left behind by a refused save is folded into `@compiled` and paints History rows in EVERY
    # project for the rest of the process — while the operator was told it was not added, and
    # the next unrelated save that DOES commit writes it to disk. So the rollback is what these
    # pin; the false answer alone was the state that shipped the phantom.
    it "leaves no phantom rule behind when the GLOBAL add never reached disk" do
      with_globals do
        with_unwritable_settings do
          with_store do |store|
            cm = Gori::Colormarker.load(store)
            cm.add("host:acme", RED, FULL, scope: GLOBAL).should be_false
            Gori::Settings.colormarker_rules.should be_empty
            cm.rules.should be_empty # nothing painting in this project either
          end
        end
      end
    end

    # A burned id is not cosmetic: a project's colormarker-override key names a global rule by
    # id, so handing a refused rule's number to the next one created leaves a project silently
    # overriding a rule it never saw.
    it "does not burn a rule id when the GLOBAL add never reached disk" do
      with_globals do
        Gori::Settings.colormarker_next_rule_id = 8_i64
        with_unwritable_settings do
          with_store do |store|
            Gori::Colormarker.load(store).add("host:acme", RED, FULL, scope: GLOBAL).should be_false
            Gori::Settings.colormarker_next_rule_id.should eq(8_i64)
          end
        end
      end
    end

    it "keeps the OLD condition live when the GLOBAL update never reached disk" do
      with_globals do
        with_unwritable_settings do
          Gori::Settings.colormarker_rules = [
            Gori::Settings::ColormarkerRule.new(1_i64, true, "", "host:acme", "red", "full"),
          ]
          with_store do |store|
            cm = Gori::Colormarker.load(store)
            cm.update(1_i64, "host:other", RED, FULL, scope: GLOBAL).should be_false
            Gori::Settings.colormarker_rules.map(&.match_filter).should eq(["host:acme"])
            cm.rules.map(&.match_filter).should eq(["host:acme"])
          end
        end
      end
    end

    # The sharpest of the five, because colour rules RESOLVE rather than compose: a swap left
    # live over a refused write means a DIFFERENT rule paints the row than the operator was just
    # told, in every project.
    it "keeps the OLD precedence when the GLOBAL move never reached disk" do
      with_globals do
        with_unwritable_settings do
          Gori::Settings.colormarker_rules = [
            Gori::Settings::ColormarkerRule.new(1_i64, true, "", "host:acme", "red", "full"),
            Gori::Settings::ColormarkerRule.new(2_i64, true, "", "host:acme", "blue", "full"),
          ]
          with_store do |store|
            cm = Gori::Colormarker.load(store)
            cm.move(1_i64, 1, GLOBAL).should be_false
            Gori::Settings.colormarker_rules.map(&.id).should eq([1_i64, 2_i64])
            cm.rules.map(&.id).should eq([1_i64, 2_i64])
            cm.match(row).try(&.color).should eq(RED) # still the rule the operator was told wins
          end
        end
      end
    end

    it "keeps the rule painting when the GLOBAL delete never reached disk" do
      with_globals do
        with_unwritable_settings do
          Gori::Settings.colormarker_rules = [
            Gori::Settings::ColormarkerRule.new(1_i64, true, "", "host:acme", "red", "full"),
          ]
          with_store do |store|
            cm = Gori::Colormarker.load(store)
            cm.remove(1_i64, GLOBAL).should be_false
            Gori::Settings.colormarker_rules.map(&.id).should eq([1_i64])
            cm.rules.map(&.id).should eq([1_i64])
          end
        end
      end
    end

    it "keeps the OLD default state when the GLOBAL enabled flip never reached disk" do
      with_globals do
        with_unwritable_settings do
          Gori::Settings.colormarker_rules = [
            Gori::Settings::ColormarkerRule.new(1_i64, true, "", "host:acme", "red", "full"),
          ]
          with_store do |store|
            cm = Gori::Colormarker.load(store)
            cm.toggle_default(1_i64, GLOBAL).should be_false
            Gori::Settings.colormarker_rules.first.enabled.should be_true
            cm.rules.first.enabled?.should be_true
          end
        end
      end
    end
  end

  describe "the render-path contract" do
    # The performance claim, made testable: `InterceptFilter.new` walks FilterAst, and doing
    # that once per row per FRAME is the failure this design exists to prevent. A future
    # refactor that moves compilation onto the render path must fail HERE, not in a frame
    # budget nobody measures.
    it "compiles each condition once per edit, not once per match" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL)
          rev = cm.revision
          200.times { cm.match(row) }
          cm.revision.should eq(rev) # matching neither recompiles nor re-snapshots
        end
      end
    end

    # `reload` rides the TUI's data_version poll (~1/sec during capture). If an unchanged rule
    # set bumped the revision, History would throw away its per-row memo every tick.
    it "does not bump the revision when nothing changed" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:acme", RED, FULL)
          rev = cm.revision
          5.times { cm.reload }
          cm.revision.should eq(rev)
          cm.add("host:other", BLUE, FULL)
          cm.revision.should be > rev
        end
      end
    end

    it "reports whether History must reserve its swatch column" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.strip_active?.should be_false
          cm.add("host:acme", RED, FULL)
          cm.strip_active?.should be_false # a full-row rule needs no column
          cm.add("host:cdn", BLUE, STRIP)
          cm.strip_active?.should be_true
          cm.toggle(cm.rules.last.id).should be_true
          cm.strip_active?.should be_false # disabling the only strip rule releases it
        end
      end
    end
  end

  describe ".rules_ahead" do
    # The bug this exists for: a rule that is not in the list yet is APPENDED to the end of its
    # OWN scope block, and every global rule resolves before every project one — so handing a
    # global candidate the whole merged list counted project rules as claiming rows they can
    # never claim, and `preview` answered "0 would be painted" for a rule that paints all of them.
    it "excludes project rules from what resolves ahead of a NEW global rule" do
      with_globals do
        with_store do |store|
          store.insert_color_rule("host:acme", RED, FULL, "p", true)
          cm = Gori::Colormarker.load(store)
          Gori::Colormarker.rules_ahead(cm.rules, 0_i64, GLOBAL).should be_empty
          # A new PROJECT rule lands behind everything, global block included.
          Gori::Colormarker.rules_ahead(cm.rules, 0_i64, Gori::Store::RuleScope::Project)
            .size.should eq(1)
        end
      end
    end

    it "answers the prefix before an EXISTING rule, by {id, scope}" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:a", RED, FULL, scope: GLOBAL)
          cm.add("host:b", BLUE, FULL, scope: GLOBAL)
          cm.add("host:c", YELLOW, FULL)
          rules = cm.rules
          second = rules[1]
          ahead = Gori::Colormarker.rules_ahead(rules, second.id, second.scope)
          ahead.map(&.match_filter).should eq(["host:a"])
        end
      end
    end

    # The two stores number independently and both count from 1, so the SCOPE half of the
    # identity is what keeps a project #1 from being resolved as global #1.
    it "does not confuse a project rule with the global rule of the same id" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("host:g", RED, FULL, scope: GLOBAL) # global #1
          cm.add("host:p", BLUE, FULL)               # project #1
          rules = cm.rules
          project_one = rules.find { |r| !r.global? }.not_nil!
          project_one.id.should eq(1_i64)
          Gori::Colormarker.rules_ahead(rules, project_one.id, project_one.scope)
            .map(&.match_filter).should eq(["host:g"])
        end
      end
    end
  end

  describe "#forget_all" do
    # `flows.id` was a reusable rowid until V39: delete the flow a store-tier rule was asked about, capture
    # another, and SQLite hands the new one the same id. Without a wholesale drop the memo
    # answered for the DELETED flow's bytes and painted a row that matches nothing.
    it "stops a reused flow id from inheriting the deleted flow's answer" do
      with_globals do
        with_store do |store|
          cm = Gori::Colormarker.load(store)
          cm.add("body:secret", RED, FULL)
          hit = captured(store, "a.test", "/", body: "secret")
          cm.match(hit).try(&.color).should eq(RED)

          store.delete_flows([hit.id]).should be_true
          reissue_rowids(store)
          reused = captured(store, "b.test", "/", body: "nothing here")
          reused.id.should eq(hit.id)                  # the premise: the rowid really is handed out again
          cm.match(reused).try(&.color).should eq(RED) # the stale answer, still cached

          cm.forget_all
          cm.match(reused).should be_nil
        end
      end
    end
  end

  describe ".summary" do
    it "renders a rule the same way every surface does" do
      unnamed = Gori::Store::ColorRule.new(1_i64, true, "status:5xx", RED, FULL)
      Gori::Colormarker.summary(unnamed).should eq("red full: status:5xx")
      named = Gori::Store::ColorRule.new(2_i64, true, "host:cdn", YELLOW, STRIP, "noise")
      Gori::Colormarker.summary(named).should eq("yellow strip: noise — host:cdn")
    end
  end
end

# Count actual id-scoped reads and model a failed read without relying on SQLite timeouts.
private class ColorReadStore < Gori::Store
  getter batches = [] of Array(Int64)
  getter lens_reads = 0
  property? fail_read = false
  property after_read : Proc(Nil)?

  def ids_matching(filter : Gori::QL::Filter, ids : Array(Int64)) : Set(Int64)?
    @batches << ids.dup
    return nil if fail_read?
    result = super
    @after_read.try(&.call)
    result
  end

  def scope_rules : Array({Int64, String, String, String})
    @lens_reads += 1
    super
  end
end

private def with_color_reads(&)
  path = File.tempname("cm-reads", ".db")
  store = ColorReadStore.open(path).as(ColorReadStore)
  begin
    yield store
  ensure
    store.close
    delete_db_files(path)
  end
end

private def color_conditions(*queries : String)
  queries.map_with_index { |q, i| Gori::Store::ColorRule.new(i.to_i64, true, q, RED, FULL, q) }.to_a
end

describe "Colormarker batch resolution" do
  it "queries only unclaimed visible ids, caches misses and preserves mixed precedence" do
    with_color_reads do |store|
      rows = %w[first second third fourth fifth].map { |name| captured(store, name, "/", body: name) }
      rules = color_conditions("host:first", "body:second", "host:third", "body:absent")
      cm = Gori::Colormarker.new(store, rules)
      cm.prefetch(rows, 0, 4)
      store.batches.should eq([rows[1, 3].map(&.id), [rows[3].id]])
      rows.first(4).map { |r| cm.match(r).try(&.name) }.should eq(["host:first", "body:second", "host:third", nil])
      cm.prefetch(rows, 0, 4)
      store.batches.size.should eq(2)
      cm.forget(rows[1].id)
      cm.prefetch(rows, 0, 4)
      store.batches.last.should eq([rows[1].id])
      cm.prefetch(rows, 4, 20)
      store.batches.last.should eq([rows[4].id])
    end
  end

  it "retries a failed batch without assigning a lower priority colour" do
    with_color_reads do |store|
      r = captured(store, "one", "/", body: "one")
      cm = Gori::Colormarker.new(store, color_conditions("body:one", "host:one"))
      store.fail_read = true
      cm.prefetch([r])
      cm.prefetched(r.id) { nil }.should be_nil
      store.batches.size.should eq(1)
      store.fail_read = false
      cm.prefetch([r])
      cm.match(r).try(&.name).should eq("body:one")
      store.batches.size.should eq(2)
    end
  end

  it "discards answers invalidated while a read was in flight" do
    with_color_reads do |store|
      r = captured(store, "one", "/", body: "one")
      cm = Gori::Colormarker.new(store, color_conditions("body:one"))
      store.after_read = -> { cm.forget(r.id) }
      cm.prefetch([r])
      cm.prefetched(r.id) { nil }.should be_nil
      store.after_read = nil
      cm.match(r).should_not be_nil
      store.batches.size.should eq(2)
    end
  end

  it "previews only candidate rows, stopping when the last is claimed" do
    with_color_reads do |store|
      one = captured(store, "one", "/", body: "a")
      captured(store, "two", "/", body: "b")
      rules = color_conditions("body:a", "body:b", "scope:in")
      Gori::Colormarker.preview(store, "host:other", rules).matched.should eq(0)
      store.batches.should be_empty
      pv = Gori::Colormarker.preview(store, "host:one", rules)
      {pv.matched, pv.painted, pv.scanned, pv.total}.should eq({1, 0, 2, 2_i64})
      store.batches.should eq([[one.id]])
      store.lens_reads.should eq(0)
      Gori::Colormarker.preview(store, "scope:out", rules)
      store.lens_reads.should eq(1)
    end
  end

  it "splits large previews and windows into bounded id lists" do
    with_color_reads do |store|
      limit = Gori::Colormarker::PREVIEW_SCAN
      req = Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "bulk.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/1.1", head: "GET / HTTP/1.1\r\n\r\n".to_slice,
        body: "bulk".to_slice, source: Gori::FlowSource::Kind::Proxy)
      Array.new(limit + 1) { store.insert_flow_deferred(req) }.each(&.receive)
      pv = Gori::Colormarker.preview(store, "body:bulk", limit: limit + 1)
      pv.painted.should eq(limit + 1)
      store.batches.map(&.size).should eq([limit, 1])
      store.batches.clear
      rows = store.recent_flows(limit + 1)
      cm = Gori::Colormarker.new(store, color_conditions("body:bulk"))
      cm.prefetch(rows)
      rows.all? { |r| cm.match(r) }.should be_true
      store.batches.map(&.size).should eq([limit, 1])
    end
  end

  it "advises on actual terms and aliases, ignoring field-like text in values" do
    Gori::Colormarker.advise("path:/host:one/body:two/ws:three").should be_empty
    Gori::Colormarker.advise("host~example").should be_empty
    Gori::Colormarker.advise("res.body:hello req.body:other").size.should eq(1)
    Gori::Colormarker.advise("HOST:one STATUS:200").size.should eq(2)
  end
end
