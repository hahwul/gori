require "../support/store"

describe "with_store isolation" do
  it "keeps writes and schema changes local to each copy of the empty database" do
    with_store do |first|
      first.set_setting("fixture", "first").should be_true
      first.@db.exec("CREATE TABLE fixture_only (id INTEGER)")
      with_store do |second|
        second.setting("fixture").should be_nil
        second.@db.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'fixture_only'").should eq(0_i64)
        second.set_setting("fixture", "second").should be_true
      end
      first.setting("fixture").should eq("first")
    end

    with_store do |fresh|
      fresh.setting("fixture").should be_nil
      fresh.@db.scalar("PRAGMA integrity_check").should eq("ok")
    end
  end
end

describe "with_store_env isolation" do
  it "restores the outer environment and discards writes even when a nested example raises" do
    original = Gori::Settings.project_env_vars
    with_store_env do |outer|
      Gori::Settings.project_env_vars = [{"LEVEL", "outer"}]
      outer.set_setting("fixture", "outer").should be_true
      expect_raises(Exception, "nested failure") do
        with_store_env do |inner|
          inner.setting("fixture").should be_nil
          inner.set_setting("fixture", "inner").should be_true
          Gori::Settings.project_env_vars = [{"LEVEL", "inner"}]
          raise "nested failure"
        end
      end
      Gori::Settings.project_env_vars.should eq([{"LEVEL", "outer"}])
      outer.setting("fixture").should eq("outer")
    end
    Gori::Settings.project_env_vars.should eq(original)
    with_store_env { |fresh| fresh.setting("fixture").should be_nil }
  end
end
