require "../support/store"
require "compress/gzip"

private alias Signature = Gori::Store::BodySignature

# A store whose writer does not index on its own, so an example says when that happens.
private def quiet_store(&)
  path = File.tempname("gori-body-search", ".db")
  store = Gori::Store.open(path, retention_flows: 0, background_index: false)
  raised = run_capturing { yield store, path }
  store.close
  delete_db_files(path)
  raise raised if raised
end

private def add(store, *, req : String | Bytes? = nil, resp : String | Bytes? = nil,
                head = "", req_head = "", type : String? = "text/html") : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "h.test", port: 80, method: "POST", target: "/", http_version: "HTTP/1.1",
    head: "POST / HTTP/1.1\r\nHost: h.test\r\n#{req_head}\r\n".to_slice, body: req.try(&.to_slice),
    source: Gori::FlowSource::Kind::Proxy))
  respond(store, id, resp, head, type) if resp
  id
end

private def respond(store, id : Int64, body : String | Bytes, head = "", type : String? = "text/html") : Nil
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\n#{head}\r\n".to_slice, body: body.to_slice, content_type: type))
end

private def gzip(text : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.print(text))
  io.to_slice
end

private def hits(store, query : String) : Array(Int64)
  store.search(Gori::QL.parse(query), 1000, raise_on_error: true).map(&.id).sort!
end

# Every query in `expected`, asked before the index has seen anything and again after: the index
# may make an answer faster, never different.
private def answers(store, expected : Hash(String, Array(Int64))) : Nil
  store.index_backlog.should be > 0
  expected.each { |query, ids| hits(store, query).should eq(ids.sort), "#{query} (not indexed)" }
  store.index_pending!
  store.index_backlog.should eq(0)
  expected.each { |query, ids| hits(store, query).should eq(ids.sort), "#{query} (indexed)" }
end

describe "body search" do
  it "finds a substring of either side, whatever its case" do
    quiet_store do |store|
      req = add(store, req: "alpharequesttoken")
      both = add(store, req: "betarequest", resp: %({"api":"MySuperSecretValue"}))
      answers(store, {"body:requesttoken"           => [req],
                      "body:supersecret"            => [both],
                      "body:betarequest"            => [both],
                      "req.body:supersecret"        => [] of Int64,
                      "resp.body:supersecret"       => [both],
                      "body:supersecret host:h"     => [both],
                      "-body:supersecret"           => [req],
                      "body:alpha OR body:betareq"  => [req, both],
                      "NOT (body:alpha OR host:zz)" => [both],
                      "body:absent"                 => [] of Int64,
                      "body:ue"                     => [req, both]})
    end
  end

  it "reads a compressed body, all of a long one, and a word the chunk framing cut" do
    quiet_store do |store|
      zipped = add(store, resp: gzip("start #{"x " * 20_000} needle-in-gzip"), head: "Content-Encoding: gzip\r\n")
      upload = add(store, req: gzip("needle-in-upload"), req_head: "Content-Encoding: gzip\r\n")
      long = add(store, resp: "x" * 300_000 + "needle-at-the-end")
      chunked = add(store, resp: "8\r\nxx split\r\n8;e=1\r\ntoken yy\r\n0\r\n\r\nGET /smuggledtail",
        head: "Transfer-Encoding: chunked\r\n")
      answers(store, {"body:needle-in-gzip"   => [zipped],
                      "body~in-gz.p$"         => [zipped],
                      "body:needle-in-upload" => [upload],
                      "body:needle-at-the"    => [long],
                      "-body:needle"          => [chunked],
                      "body:splittoken"       => [chunked],
                      "body~splitto[k]en"     => [chunked],
                      "body:smuggledtail"     => [chunked],
                      "body~8;e=1"            => [chunked]})
    end
  end

  it "reads the kept part of a body the capture cut short" do
    quiet_store do |store|
      packed = gzip((0..9000).join(' '))
      id = add(store, resp: packed[0, packed.size // 2], head: "Content-Encoding: gzip\r\n")
      answers(store, {"body:\"1 2 3 4 5\"" => [id], "body:\"8999 9000\"" => [] of Int64})
    end
  end

  it "finds a needle JSON or a form escaped" do
    quiet_store do |store|
      json = add(store, resp: %q({"name":"\ub85c\uadf8\uc778","u":"https:\/\/a.test\/login"}), type: "application/json")
      form = add(store, req: "name=%EB%A1%9C%EA%B7%B8%EC%9D%B8")
      plain = add(store, resp: "로그인 a.test/login")
      answers(store, {"body:로그인"            => [json, form, plain],
                      "body:a.test/login"   => [json, plain],
                      "body~로그인"            => [plain],
                      "body~a\\.test/login" => [plain]})
    end
  end

  it "finds text as it reads, however a form, JSON or HTML wrote it" do
    quiet_store do |store|
      form = add(store, req: "mail=user%40example.com&note=hello+there&u=https%3A%2F%2Fin.test%2Fx",
        req_head: "Content-Type: application/x-www-form-urlencoded\r\n")
      json = add(store, resp: %q({"a":"say \"hi there\"","h":"\u003cimg src=x\u003e","m":"user@example.com"}), type: "application/json")
      html = add(store, resp: "<a href='?a=1&amp;b=2'>Tom &amp; Jerry&#39;s</a>")
      code = add(store, resp: "var s = hello+there;", type: "text/javascript")
      answers(store, {"body:user@example.com"      => [form, json],
                      %(body:"hello there")        => [form],
                      "body:https://in.test/x"     => [form],
                      %q(body:"say \"hi there\"")  => [json],
                      "body:<img"                  => [json],
                      "body:a=1&b=2"               => [html],
                      %(body:"Tom & Jerry's")      => [html],
                      "body:hello+there"           => [form, code],
                      "resp.body:user@example.com" => [json],
                      "-body:user@example.com"     => [html, code],
                      "body~user@example"          => [json]})
    end
  end

  it "takes + for a space in a posted form alone" do
    quiet_store do |store|
      form = add(store, req: "q=1+1&r=2", req_head: "Content-Type: application/x-www-form-urlencoded\r\n")
      json = add(store, req: %({"calc":"1+1"}), req_head: "Content-Type: application/json\r\n", resp: "1+1")
      answers(store, {"body:1+1" => [form, json], %(body:"1 1") => [form], %(-body:"1 1") => [json], %(resp.body:"1 1") => [] of Int64})
    end
  end

  it "leaves binary bodies to body~, judging them by their bytes" do
    quiet_store do |store|
      png = add(store, resp: "\x89PNG\r\n\x1a\n\0\0needlebytes", type: "image/png")
      env = add(store, resp: "SECRET=needlebytes", type: "application/octet-stream")
      odd = add(store, resp: "\x1f\x9d\0\0needlebytes", head: "Content-Encoding: compress\r\n")
      answers(store, {"body:needlebytes"  => [env],
                      "-body:needlebytes" => [png, odd],
                      "body~needle.ytes"  => [png, env, odd],
                      "body~absen."       => [] of Int64})
    end
  end

  it "answers rpc: and llm: over compressed requests too" do
    quiet_store do |store|
      call = %({"jsonrpc":"2.0","id":1,"method":"tools/call"})
      rpc = add(store, req: gzip(call), req_head: "Content-Encoding: gzip\r\n")
      llm = add(store, req: %({"model":"gpt-9","messages":[]}))
      answers(store, {"rpc:tools/" => [rpc], "llm:gpt" => [llm], "llm:true" => [llm], "llm:false" => [rpc]})
    end
  end

  it "bounds what a colour rule reads of each side" do
    quiet_store do |store|
      add(store, resp: "x" * 5000 + "needle")
      add(store, resp: gzip("x" * 5000 + "needle"), head: "Content-Encoding: gzip\r\n")
      2.times do
        store.search(Gori::QL.parse("body:needle", body_max: 4000), 10).should be_empty
        store.search(Gori::QL.parse("body:needle", body_max: 6000), 10).size.should eq(2)
        store.index_pending!
      end
    end
  end

  # Every kind of body, by content and framing, against a decode-and-scan of the same rows.
  it "agrees with reading every body, over random ones" do
    rng = Random.new(41)
    words = ["alpha", "Beta", "gamma", "delta/one", "token=", "로그인", "café", "{\"id\":", "42", "<div>", "\\/", "\\u00e9"]
    quiet_store do |store|
      texts = {} of Int64 => String
      120.times do
        text = Array.new(rng.rand(1..60)) { words.sample(rng) }.join(' ')
        id = case rng.rand(3)
             when 0 then add(store, resp: gzip(text), head: "Content-Encoding: gzip\r\n")
             when 1 then add(store, req: text)
             else        add(store, resp: "#{text.bytesize.to_s(16)}\r\n#{text}\r\n0\r\n\r\n", head: "Transfer-Encoding: chunked\r\n")
             end
        texts[id] = text
      end
      expected = {} of String => Array(Int64)
      ["alpha beta", "gamma gamma", "로그인 café", "{\"id\": 42", "<div> token="].each do |needle|
        ids = texts.compact_map { |id, text| id if text.downcase.includes?(needle.downcase) }
        expected["body:#{needle.inspect}"] = ids
        expected["-body:#{needle.inspect}"] = texts.keys - ids
        expected[%(body~"#{Regex.escape(needle).gsub('"', %(\\"))}")] = texts.compact_map { |id, text| id if text.includes?(needle) }
      end
      answers(store, expected)
    end
  end
end

describe "the search index" do
  it "queues a flow when a body lands, and none for a flow without one" do
    quiet_store do |store|
      add(store)
      store.index_backlog.should eq(0)
      id = add(store, req: "firstpass")
      store.index_backlog.should eq(1)
      store.index_pending!.should eq(1)
      # The indexer had been here before the response: it must come back for it.
      respond(store, id, "secondpass")
      store.index_backlog.should eq(1)
      store.index_pending!
      hits(store, "body:firstpass").should eq([id])
      hits(store, "body:secondpass").should eq([id])
      respond(store, id, "thirdpass")
      store.index_pending!
      hits(store, "body:secondpass").should be_empty
      hits(store, "body:thirdpass").should eq([id])
    end
  end

  it "works through more flows than one batch, and keeps the rest for the next process" do
    quiet_store do |store, path|
      count = Gori::Store::INDEX_BATCH * 2 + 3
      count.times { add(store, req: "batchtoken") }
      store.index_backlog(10).should eq(10)
      again = Gori::Store.open(path, background_index: false)
      again.index_backlog.should eq(count)
      again.index_pending!.should eq(count)
      again.close
      store.index_backlog.should eq(0)
      hits(store, "body:batchtoken").size.should eq(count)
    end
  end

  it "goes with its flow on a delete, a clear and a prune" do
    rows = ->(store : Gori::Store) { store.@db.scalar("SELECT COUNT(*) FROM body_signatures").as(Int64) }
    quiet_store do |store|
      ids = Array.new(5) { add(store, req: "doomed") }
      store.index_pending!
      store.delete_flow(ids[0])
      store.delete_flows(ids[1..2])
      rows.call(store).should eq(2)
      store.clear_flows
      rows.call(store).should eq(0)
    end
    path = File.tempname("gori-body-prune", ".db")
    db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil, retention_flows: 5, prune_interval: 10, background_index: false)
    12.times { add(store, req: "pruned") }
    store.flush
    kept = {store.count, rows.call(store)}
    store.close
    delete_db_files(path)
    kept.should eq({kept[1], kept[1]})
    kept[1].should be < 12
  end

  it "gives up at once when a budgeted pass meets another writer, and waits without a budget" do
    quiet_store do |store, path|
      add(store, req: "contended")
      peer = DB.open("sqlite3:#{path}?journal_mode=wal")
      lock = peer.checkout
      lock.exec("BEGIN IMMEDIATE")
      started = Time.instant
      store.index_pending!(1.second).should eq(0)
      (Time.instant - started).should be < 500.milliseconds
      hits(store, "body:contended").size.should eq(1)
      lock.exec("ROLLBACK")
      lock.release
      peer.close
      store.index_pending!.should eq(1)
    end
  end

  it "is worked off by a one-shot search only when it is long, and never on a read-only store" do
    quiet_store do |store, path|
      body = Gori::QL.parse("body:needle")
      Gori::Store::INDEX_WORTH.times { add(store, req: "x") }
      store.index_for(body)
      store.index_backlog.should eq(Gori::Store::INDEX_WORTH)
      last = add(store, req: "needle")
      store.index_for(Gori::QL.parse("host:h.test"))
      store.index_backlog.should eq(Gori::Store::INDEX_WORTH + 1)
      reader = Gori::Store.open(path, read_only: true)
      reader.index_for(body)
      hits(reader, "body:needle").should eq([last])
      reader.close
      store.index_for(body)
      store.index_backlog.should eq(0)
    end
  end

  it "spells an indexed body with nothing in it apart from a queued one" do
    quiet_store do |store|
      add(store, req: "ab")
      store.index_pending!
      store.@db.scalar("SELECT typeof(sig) || length(sig) FROM body_signatures").should eq("blob0")
      hits(store, "body:ab").size.should eq(1) # too short for the index, so it is read
      hits(store, "body:abc").should be_empty
    end
  end

  # V63 signatures lack the escaped ASCII and the two-character words, and would answer "no".
  it "queues what an older index answered wrongly" do
    quiet_store do |store, path|
      id = add(store, req: "mail=user%40example.com")
      store.index_pending!
      # What V63 held for this body: the runs of the text as sent.
      old = Signature.build([{Bytes.empty, "mail=user_40example.com".to_slice, nil}] of Signature::Side)
      store.@db.exec("UPDATE body_signatures SET sig = ?", old)
      hits(store, "body:r@example").should be_empty
      store.@db.exec("PRAGMA user_version = 63")
      again = Gori::Store.open(path, retention_flows: 0, background_index: false)
      begin
        again.index_backlog.should eq(1)
        hits(again, "body:r@example").should eq([id])
        again.index_pending!
        hits(again, "body:r@example").should eq([id])
      ensure
        again.close
      end
    end
  end

  # An upgrade from the trigram table: the flows are there, nothing is indexed, and every one is
  # queued. `flows.fts_dirty` stays behind as a dead column.
  it "queues every flow of an older project and drops its trigram table" do
    path = File.tempname("gori-body-upgrade", ".db")
    DB.open("sqlite3:#{path}") do |db|
      db.using_connection do |conn|
        install_legacy_schema(conn, 62)
        {7 => 1, 8 => 0}.each do |id, state|
          conn.exec("INSERT INTO flows (id, created_at, scheme, host, port, method, target, http_version, request_head, " \
                    "request_size, state) VALUES (?, 1, 'http', 'h.test', 80, 'GET', '/', 'HTTP/1.1', X'00', 1, ?)", id, state)
        end
        conn.exec("UPDATE flows SET response_body = ? WHERE id = 7", ("x" * 9000 + "deepneedle").to_slice)
      end
    end
    store = Gori::Store.open(path, background_index: false)
    raised = run_capturing do
      hits(store, "body:deepneedle").should eq([7_i64])
      store.index_pending!.should eq(1)
      hits(store, "body:deepneedle").should eq([7_i64])
      # An older gori still capturing into the project writes this response and queues nothing.
      store.@db.exec("UPDATE flows SET state = 1, response_body = ? WHERE id = 8", "lateneedle".to_slice)
      store.index_pending!
      hits(store, "body:lateneedle").should eq([8_i64])
      store.@db.query_all("SELECT name FROM sqlite_master WHERE name LIKE '%fts%'", as: String).should be_empty
    end
    store.close
    delete_db_files(path)
    raise raised if raised
  end
end
