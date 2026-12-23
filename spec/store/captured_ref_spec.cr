require "../support/store"

# What a session row says about its bytes once no flow is left to say it (`Store::CAPTURED`).

private def ref_flow(store : Gori::Store, head : String, body : String? = nil) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "ref.test", port: 80, method: "GET", target: "/",
    http_version: "HTTP/1.1", head: head.to_slice, body: body.try(&.to_slice),
    source: Gori::FlowSource::Kind::Proxy))
end

private def sessions_of(store : Gori::Store, text : String, flow_id : Int64?) : Nil
  store.insert_repeater("http://ref.test", text.to_slice, false, true, flow_id, 0)
  store.insert_fuzz_session("http://ref.test", text, false, nil, "{}", flow_id, 0)
  store.insert_miner_session("http://ref.test", text.to_slice, false, nil, "{}", flow_id, 0)
  store.insert_sequencer_session("http://ref.test", text.to_slice, false, nil, "{}", flow_id, 0)
end

private def provenance(store : Gori::Store) : Array({Int64?, Bool})
  [store.repeaters.map { |r| {r.flow_id, r.captured?} },
   store.fuzz_sessions.map { |r| {r.flow_id, r.captured?} },
   store.miner_sessions.map { |r| {r.flow_id, r.captured?} },
   store.sequencer_sessions.map { |r| {r.flow_id, r.captured?} }].flatten
end

private PLAIN = "GET /p?id=1 HTTP/1.1\r\nHost: ref.test\r\n\r\n"

describe "Store::CAPTURED" do
  around_each { |example| with_env_syntax(Gori::Env::Syntax::Namespaced) { example.run } }

  {"a name"                => {"GET /?a=$ENV.SECRET HTTP/1.1\r\nHost: ref.test\r\n\r\n", nil},
   "a marker in the body"  => {"POST / HTTP/1.1\r\nHost: ref.test\r\n\r\n", "a=§x¦exec:id§"},
   "a bare LF in the head" => {"GET / HTTP/1.1\r\nX: 1\nY: 2\r\nHost: ref.test\r\n\r\n", nil},
  }.each do |what, (head, body)|
    {false, true}.each do |clear|
      it "keeps every session of a capture with #{what} a capture when History is #{clear ? "cleared" : "deleted from"}" do
        with_store do |store|
          id = ref_flow(store, head, body)
          sessions_of(store, "#{head}#{body}", id)
          provenance(store).should eq([{id, true}] * 4)
          clear ? store.clear_flows : store.delete_flow(id)
          provenance(store).should eq([{nil, true}] * 4)
          store.clear_flows # a later clear has no flow to ask, and leaves the answer alone
          provenance(store).should eq([{nil, true}] * 4)
        end
      end
    end
  end

  # Its two readings are the same bytes, and a draft fills in the name the operator typed since.
  it "makes the sessions of an ordinary capture drafts, as a session with no flow is" do
    with_store do |store|
      id = ref_flow(store, PLAIN)
      sessions_of(store, PLAIN.sub("id=1", "id=$ENV.TOKEN"), id)
      sessions_of(store, PLAIN, nil)
      store.delete_flow(id)
      provenance(store).should eq([{nil, false}] * 8)
    end
  end

  # A row says one thing for all of its text, and what the operator typed has to keep working.
  it "makes a session a draft when it holds a name its capture did not bring" do
    with_store do |store|
      head = "POST /?a=$ENV.SECRET HTTP/1.1\r\nHost: ref.test\r\n\r\n"
      id = ref_flow(store, head, "§ 1 BGB")
      sessions_of(store, "#{head.sub("Host", "X-Sid: $ENV.TOKEN\r\nHost")}§ 1 BGB", id)
      store.delete_flow(id)
      provenance(store).should eq([{nil, false}] * 4)
    end
  end

  it "counts a marker the capture did not bring too, except in a Fuzzer template" do
    with_store do |store|
      head = "GET /?a=$ENV.SECRET&b=1 HTTP/1.1\r\nHost: ref.test\r\n\r\n"
      id = ref_flow(store, head)
      sessions_of(store, head.sub("b=1", "b=§1§"), id)
      store.delete_flow(id)
      store.repeaters.first.captured?.should be_false
      store.fuzz_sessions.first.captured?.should be_true
    end
  end

  it "marks a new row only for the text a capture brought" do
    seed = "GET /?a=$ENV.SECRET HTTP/1.1\r\n\r\n"
    ref = ->(captured : String?, text : String) { Gori::Store.captured_ref(captured, text) }
    ref.call(seed, seed).should eq(Gori::Store::CAPTURED)
    ref.call(seed, seed.sub("/?", "/?b=2&")).should eq(Gori::Store::CAPTURED)
    ref.call(seed, seed.sub("/?", "/?b=$ENV.TOKEN&")).should be_nil
    ref.call(seed, seed.sub("/?", "/?b=§1§&")).should be_nil
    ref.call(nil, seed).should be_nil
    ref.call(PLAIN, PLAIN).should be_nil
    # Which part the capture brought is unknown: its `§` stay data, and a name resolves.
    ref.call("", "a=§1§").should eq(Gori::Store::CAPTURED)
    ref.call("", "a=§1§ $ENV.TOKEN").should be_nil
  end

  it "releases a row when a tab saves something typed into it" do
    with_store do |store|
      text = "GET /?a=$ENV.SECRET HTTP/1.1\r\nHost: ref.test\r\n\r\n"
      sessions_of(store, text, Gori::Store::CAPTURED)
      row, fuzz = store.repeaters.first.id, store.fuzz_sessions.first.id
      {false, true}.each do |typed|
        store.update_repeater(row, "http://ref.test", text.to_slice, false, true, typed_over: typed).should be_true
        store.update_fuzz_session(fuzz, "http://ref.test", text, false, nil, "{}", typed_over: typed).should be_true
        {store.repeaters.first.captured?, store.fuzz_sessions.first.captured?}.should eq({!typed, !typed})
      end
    end
  end

  it "leaves a session of another flow alone" do
    with_store do |store|
      gone, kept = Array.new(2) { ref_flow(store, "GET /?a=$ENV.SECRET HTTP/1.1\r\nHost: ref.test\r\n\r\n") }
      sessions_of(store, PLAIN, kept)
      store.delete_flows([gone]).should be_true
      provenance(store).should eq([{kept, true}] * 4)
    end
  end

  it "reads the client's WebSocket frames too" do
    with_store do |store|
      {"$ENV.SECRET" => true, "hello" => false}.each do |frame, captured|
        id = ref_flow(store, PLAIN)
        store.insert_ws_message(id, "out", 1, frame.to_slice)
        row = store.insert_repeater("http://ref.test", PLAIN.to_slice, false, true, id, 0)
        store.flush
        store.delete_flow(id)
        store.get_repeater(row).not_nil!.captured?.should eq(captured)
      end
    end
  end

  it "makes the row a draft again when a headless edit replaces the request, and not on a tab's save" do
    with_store do |store|
      text = "GET /?a=$ENV.SECRET HTTP/1.1\r\nHost: ref.test\r\n\r\n"
      id = store.insert_repeater("http://ref.test", text.to_slice, false, true, Gori::Store::CAPTURED, 0)
      captured = -> { store.get_repeater(id).not_nil!.captured? }
      store.update_repeater(id, "http://two.test", text.to_slice, false, true, edited: true).should be_true
      captured.call.should be_true
      store.update_repeater(id, "http://two.test", PLAIN.to_slice, false, true).should be_true
      captured.call.should be_true
      store.update_repeater(id, "http://two.test", text.to_slice, false, true, edited: true).should be_true
      captured.call.should be_false
    end
  end
end
