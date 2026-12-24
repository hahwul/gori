require "../spec_helper"

describe "OAST persistence (V39)" do
  it "migrates to the current schema version with the OAST tables" do
    with_store do |store|
      store.@db.scalar("PRAGMA user_version").should eq(Gori::Store::Schema::VERSION)
      # tables exist + are queryable
      store.oast_providers.should be_empty
      store.oast_sessions.should be_empty
    end
  end

  it "round-trips providers with enable + delete" do
    with_store do |store|
      id = store.insert_oast_provider("Public Interactsh", "interactsh", "https://oast.pro", nil, true, 0)
      id.should be > 0
      store.insert_oast_provider("My BOAST", "BOAST", "https://odiss.eu:2096/events", "sekret", true, 1)
      list = store.oast_providers
      list.size.should eq(2)
      list.first.name.should eq("Public Interactsh")
      list.first.enabled?.should be_true

      store.set_oast_provider_enabled(id, false)
      store.oast_providers.find { |p| p.id == id }.not_nil!.enabled?.should be_false

      store.update_oast_provider(id, "Renamed", "interactsh", "https://oast.live", "tok", true)
      updated = store.oast_providers.find { |p| p.id == id }.not_nil!
      updated.name.should eq("Renamed")
      updated.host.should eq("https://oast.live")
      updated.token.should eq("tok")

      store.delete_oast_provider(id)
      store.oast_providers.size.should eq(1)
    end
  end

  it "persists a session incl. the RSA private key PEM and its callbacks" do
    with_store do |store|
      sid = store.insert_oast_session(nil, "interactsh", "https://oast.pro", "corr20", "sec13",
        "-----BEGIN PRIVATE KEY-----\nAAA\n-----END PRIVATE KEY-----", nil)
      sid.should be > 0
      s = store.get_oast_session(sid).not_nil!
      s.kind.should eq("interactsh")
      s.correlation_id.should eq("corr20")
      s.private_key_pem.not_nil!.should contain("BEGIN PRIVATE KEY")

      store.insert_oast_callback(sid, "uid-1", "dns", "A", "1.2.3.4", "corr20abc.oast.pro",
        "raw".to_slice, nil, 1000_i64)
      store.oast_callbacks_since(0).count(&.session_id.==(sid)).should eq(1)
    end
  end

  it "dedups callbacks by (session_id, provider_uid) and loads incrementally" do
    with_store do |store|
      sid = store.insert_oast_session(nil, "custom-http", "https://x/log", "c", "", nil, nil)
      store.insert_oast_callback(sid, "uid-1", "http", "GET", "10.0.0.1", "x", "a".to_slice, nil, 10_i64)
      store.insert_oast_callback(sid, "uid-1", "http", "GET", "10.0.0.1", "x", "a".to_slice, nil, 11_i64) # dup
      store.insert_oast_callback(sid, "uid-2", "http", "POST", "10.0.0.2", "x", "b".to_slice, nil, 12_i64)

      all = store.oast_callbacks_since(0).select(&.session_id.==(sid))
      all.size.should eq(2) # the duplicate uid-1 was ignored
      all.map(&.provider_uid).should eq(["uid-1", "uid-2"])

      # incremental watermark: only rows after the first id
      first_id = all.first.id
      store.oast_callbacks_since(first_id).select(&.session_id.==(sid)).map(&.provider_uid).should eq(["uid-2"])
    end
  end

  it "folds all sessions' new callbacks in one watermark query (oast_callbacks_since)" do
    with_store do |store|
      s1 = store.insert_oast_session(nil, "custom-http", "https://a/log", "c1", "", nil, nil)
      s2 = store.insert_oast_session(nil, "custom-http", "https://b/log", "c2", "", nil, nil)
      store.insert_oast_callback(s1, "u1", "http", "GET", "10.0.0.1", "a", "a".to_slice, nil, 10_i64)
      store.insert_oast_callback(s2, "u2", "http", "GET", "10.0.0.2", "b", "b".to_slice, nil, 11_i64)

      # from 0: both sessions' callbacks, oldest id first
      first = store.oast_callbacks_since(0_i64)
      first.map(&.provider_uid).should eq(["u1", "u2"])
      first.map(&.session_id).should eq([s1, s2])

      # watermark past the last row → nothing, until a new callback lands on EITHER session
      watermark = first.last.id
      store.oast_callbacks_since(watermark).should be_empty
      store.insert_oast_callback(s1, "u3", "dns", "A", "10.0.0.3", "a", "c".to_slice, nil, 12_i64)
      store.oast_callbacks_since(watermark).map(&.provider_uid).should eq(["u3"])
    end
  end

  it "files a batch in one commit and names the row of each, held or new" do
    with_store do |store|
      sid = store.insert_oast_session(nil, "custom-http", "https://a/log", "c1", "", nil, nil)
      cb = ->(uid : String) {
        Gori::Store::OastCallbackRecord.new(0_i64, sid, 10_i64, uid, "dns", nil, nil, "x", Bytes.empty, nil)
      }
      first = store.insert_oast_callbacks([cb.call("u1"), cb.call("u2")]).not_nil!
      again = store.insert_oast_callbacks([cb.call("u3"), cb.call("u1"), cb.call("u3")]).not_nil!
      again[1].should eq(first[0])
      again[0].should eq(again[2])
      store.oast_callbacks_since(0).map(&.id).should eq([first[0], first[1], again[0]])
      store.insert_oast_callbacks([] of Gori::Store::OastCallbackRecord).should eq([] of Int64)
    end
  end

  it "answers nil, and files nothing, when a batch is refused" do
    with_store do |store|
      sid = store.insert_oast_session(nil, "custom-http", "https://a/log", "c1", "", nil, nil)
      store.@db.exec("CREATE TRIGGER refuse_u2 BEFORE INSERT ON oast_callbacks " \
                     "WHEN NEW.provider_uid = 'u2' BEGIN SELECT RAISE(ABORT, 'busy'); END")
      batch = %w[u1 u2].map do |uid|
        Gori::Store::OastCallbackRecord.new(0_i64, sid, 10_i64, uid, "dns", nil, nil, "x", "r".to_slice, nil)
      end
      store.insert_oast_callbacks(batch).should be_nil
      store.oast_callback_count(sid).should eq(0)
    end
  end

  it "reads the newest rows without their raw sides, and each raw pair by id" do
    with_store do |store|
      s1 = store.insert_oast_session(nil, "custom-http", "https://a/log", "c1", "", nil, nil)
      s2 = store.insert_oast_session(nil, "custom-http", "https://b/log", "c2", "", nil, nil)
      store.insert_oast_callback(s1, "u1", "http", "GET", "10.0.0.1", "a", "req".to_slice, "resp".to_slice, 10_i64)
      store.insert_oast_callback(s2, "u2", "dns", nil, nil, "b", Bytes.empty, nil, 11_i64)
      store.insert_oast_callback(s1, "u3", "dns", "A", "10.0.0.3", "c", "c".to_slice, nil, 12_i64)

      rows = store.oast_callback_rows(0_i64, 2)
      rows.map(&.provider_uid).should eq(["u2", "u3"]) # the newest two, oldest first
      store.oast_callback_rows(rows.first.id, 2).map(&.provider_uid).should eq(["u3"])

      store.oast_callback_raw(rows.first.id - 1).should eq({"req".to_slice, "resp".to_slice})
      store.oast_callback_raw(rows.first.id).should eq({Bytes.empty, nil})
      store.oast_callback_raw(999_i64).should be_nil

      store.oast_callback_counts.should eq({s1 => 2, s2 => 1})
      store.oast_callback_counts(rows.first.id).should eq({s1 => 1, s2 => 1})
      store.oast_callbacks_since(0_i64, 1).map(&.provider_uid).should eq(["u1"])
    end
  end
end
