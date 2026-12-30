require "../support/store"

describe "Store#setting_is?" do
  it "answers whether the key holds exactly the value, with nil meaning no row" do
    with_store do |store|
      store.setting_is?("k", nil).should be_true
      store.setting_is?("k", "").should be_false

      store.set_setting("k", "abc")
      store.setting_is?("k", "abc").should be_true
      store.setting_is?("k", nil).should be_false
      store.setting_is?("k", "abd").should be_false
      store.setting_is?("k", "abc ").should be_false
      store.setting_is?("k", "ABC").should be_false # byte equality, not a collation

      store.set_setting("k", "")
      store.setting_is?("k", "").should be_true
      store.setting_is?("k", nil).should be_false
    end
  end

  it "compares a large value byte for byte" do
    with_store do |store|
      big = "x" * 1_000_000 + "é\r\n"
      store.set_setting("big", big)
      store.setting_is?("big", big).should be_true
      store.setting_is?("big", big.rchop).should be_false
      store.setting_is?("big", "#{big[0, big.size - 1]}\r").should be_false
    end
  end
end

describe "Store#mcp_host_grants (#1585)" do
  it "adds a grant once and reads the list back" do
    with_store do |store|
      store.mcp_host_grants.should be_empty
      store.add_mcp_host_grant("acme.test").should be_true
      store.add_mcp_host_grant("acme.test:8443").should be_true
      store.add_mcp_host_grant("acme.test").should be_true
      store.mcp_host_grants.should eq(["acme.test", "acme.test:8443"])
    end
  end

  it "drops a host's grants, bare or with any port, in the override key form" do
    with_store do |store|
      %w[acme.test ACME.test.:8443 acme.test:443 acme.testx other.test:443].each { |g| store.add_mcp_host_grant(g).should be_true }
      store.add_mcp_host_grant("acme.test:443", Gori::Store::MCP_WAIVER_GRANTS_KEY).should be_true
      store.add_mcp_host_grant("other.test", Gori::Store::MCP_WAIVER_GRANTS_KEY).should be_true
      store.drop_mcp_host_grants("Acme.Test")
      store.mcp_host_grants(Gori::Store::MCP_WAIVER_GRANTS_KEY).should eq(["other.test"])
      store.mcp_host_grants.should eq(["acme.testx", "other.test:443"])
      store.drop_mcp_host_grants("none.test")
      store.mcp_host_grants.should eq(["acme.testx", "other.test:443"])
    end
  end

  it "reads a row that is not a list of strings as no grants" do
    with_store do |store|
      store.set_setting(Gori::Store::MCP_HOST_GRANTS_KEY, %({"acme.test":true})).should be_true
      store.mcp_host_grants.should be_empty
    end
  end
end

describe Gori::Store::SettingCheck do
  it "requires the same reader, its own writes and peer commits to agree" do
    with_store do |store|
      text = "A" * 65536 + "🙂"
      check = Gori::Store::SettingCheck.new("long", text)
      store.setting_is?(check).should be_false
      store.set_setting("long", text).should be_true
      3.times { store.setting_is?(check).should be_true }
      # A write on the very same reader leaves data_version alone.
      store.@db.using_connection do |reader|
        version = reader.scalar("PRAGMA main.data_version")
        reader.exec("UPDATE settings SET value = ? WHERE key = ?", text.rchop + "🙃", "long")
        reader.scalar("PRAGMA main.data_version").should eq(version)
      end
      store.setting_is?(check).should be_false
      store.set_setting("long", text).should be_true
      store.setting_is?(check).should be_true
      store.set_setting("unrelated", "edited").should be_true
      store.setting_is?(check).should be_true
      # Make the following checkout use another connection to the same file.
      store.@db.using_connection do |_held|
        store.set_setting("long", text + "x").should be_true
        store.setting_is?(check).should be_false
      end
      store.setting_is?(check).should be_false
      store.set_setting("long", text).should be_true
      store.setting_is?(check).should be_true
      store.delete_setting("long").should be_true
      store.setting_is?(check).should be_false
    end
  end

  it "keeps missing, empty and small values distinct across bindings" do
    with_store do |first|
      with_store do |second|
        [nil, "", "A", "x" * 32767, "x" * 32768].each do |text|
          check = Gori::Store::SettingCheck.new("key", text)
          first.set_setting("key", text).should be_true if text
          second.set_setting("key", "other").should be_true
          2.times do
            first.setting_is?(check).should be_true
            second.setting_is?(check).should be_false
          end
        end
      end
    end
  end
end
