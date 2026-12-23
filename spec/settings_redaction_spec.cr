require "./spec_helper"
require "file_utils"

# The `redaction` section of settings.json (#1035): what a hand-edited file can and cannot do
# to it, what an untouched install writes, and the key file behind the placeholder tags.
#
# Driven through a REAL file under a per-example GORI_HOME, the way the rest of
# spec/settings_spec.cr is: `load` and `save` are where the tolerance and the 3-way merge live,
# so a spec that poked the parser directly would test neither.
private def with_settings_home(json : String? = nil, &)
  dir = File.tempname("gori-settings-redaction")
  Dir.mkdir_p(dir)
  prev_home = ENV["GORI_HOME"]?
  begin
    ENV["GORI_HOME"] = dir
    File.write(Gori::Settings.path, json) if json
    Gori::Settings.load
    yield
  ensure
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    FileUtils.rm_rf(dir)
    Gori::Settings.redaction_profiles = [] of Gori::Redact::Profile
    Gori::Settings.redaction_active = ""
    Gori::Settings.redaction_default = false
  end
end

# `Redact.salt` is process-wide, so an example that makes a key starts with none and leaves none.
private def with_no_key(&)
  before = Gori::Redact.salt
  Gori::Redact.salt = ""
  yield
ensure
  Gori::Redact.salt = before if before
end

describe "Settings redaction section" do
  it "reads profiles, the active name and the default switch" do
    with_settings_home(<<-JSON) do
      {"redaction":{"active":"strict","default":true,"profiles":[
        {"name":"strict","description":"all of it","json_fields":["password"],
         "json_pointers":["/a/b"],"form_keys":["pwd"],"patterns":["x[0-9]"]}]}}
      JSON
      Gori::Settings.redaction_active.should eq "strict"
      Gori::Settings.redaction_default?.should be_true
      p = Gori::Settings.redaction_profiles.first
      p.name.should eq "strict"
      p.description.should eq "all of it"
      p.json_fields.should eq ["password"]
      p.json_pointers.should eq ["/a/b"]
      p.form_keys.should eq ["pwd"]
      p.patterns.should eq ["x[0-9]"]
    end
  end

  it "drops an entry with no usable name instead of failing the load" do
    with_settings_home(%({"redaction":{"profiles":[{"json_fields":["a"]},{"name":"  "},{"name":"ok"}]}})) do
      Gori::Settings.redaction_profiles.map(&.name).should eq ["ok"]
      Gori::Settings.load_degraded?.should be_false
    end
  end

  it "drops a rule entry that is not a string" do
    with_settings_home(%({"redaction":{"profiles":[{"name":"p","json_fields":["a",7,null,"  ","b"]}]}})) do
      Gori::Settings.redaction_profiles.first.json_fields.should eq ["a", "b"]
    end
  end

  it "keeps the current values for a section of the wrong JSON type" do
    with_settings_home(%({"redaction":"nope"})) do
      Gori::Settings.redaction_profiles.should be_empty
      Gori::Settings.redaction_active.should eq ""
      Gori::Settings.load_degraded?.should be_false
    end
  end

  it "writes no redaction section for an untouched install" do
    with_settings_home do
      with_no_key do
        Gori::Settings.save.should be_true
        JSON.parse(File.read(Gori::Settings.path))["redaction"]?.should be_nil
      end
    end
  end

  it "round-trips a profile through the file" do
    with_settings_home do
      written = Gori::Redact::Profile.new("p", "d", ["f"], ["/x"], ["k"], ["r"])
      Gori::Settings.redaction_profiles = [written]
      Gori::Settings.redaction_active = "p"
      Gori::Settings.redaction_default = true
      Gori::Settings.save.should be_true
      Gori::Settings.load
      Gori::Settings.redaction_profiles.should eq [written]
      Gori::Settings.redaction_active.should eq "p"
      Gori::Settings.redaction_default?.should be_true
    end
  end

  describe "the placeholder salt" do
    it "is made once, in a file of its own, and read back by the next process" do
      with_settings_home do
        with_no_key do
          Gori::Settings.arm_redaction.should be_true
          made = Gori::Redact.salt
          made.should match(/\A[0-9a-f]{64}\z/)
          File.read(Gori::Paths.redaction_key_file).should eq(made)
          {% unless flag?(:win32) %}
            File.info(Gori::Paths.redaction_key_file).permissions.value.should eq(0o600)
          {% end %}
          # A second arm does not make another: the tags in yesterday's export have to keep meaning
          # the same thing as the ones in today's.
          Gori::Settings.arm_redaction
          Gori::Redact.salt.should eq made
          Gori::Redact.salt = ""
          Gori::Settings.arm_redaction.should be_true
          Gori::Redact.salt.should eq made
        end
      end
    end

    # `app.cr` starts the first-run wizard when there is no settings.json, and saving one that does
    # not parse replaces it with the defaults.
    it "never makes or rewrites settings.json, whatever is in it" do
      {nil, "", "{\n  \"network\": {\"bind_port\": 9191},\n}\n", %({"theme": "dark"})}.each do |content|
        with_settings_home(content) do
          with_no_key do
            Gori::Settings.arm_header_tags
            Gori::Redact.salt.should_not be_empty
            (File.read(Gori::Settings.path) if File.exists?(Gori::Settings.path)).should eq(content)
          end
        end
      end
    end

    it "stays out of a settings.json this process saves later" do
      with_settings_home do
        with_no_key do
          Gori::Settings.arm_redaction.should be_true
          Gori::Settings.redaction_active = "p"
          Gori::Settings.save.should be_true
          JSON.parse(File.read(Gori::Settings.path))["redaction"].as_h.keys.should eq(["active"])
        end
      end
    end

    it "is the one settings.json holds, in an install that has one there" do
      with_settings_home(%({"redaction":{"salt":"old-salt"}})) do
        Gori::Settings.arm_redaction.should be_true
        Gori::Redact.salt.should eq("old-salt")
        File.exists?(Gori::Paths.redaction_key_file).should be_false
        Gori::Settings.save.should be_true
        JSON.parse(File.read(Gori::Settings.path))["redaction"]["salt"].as_s.should eq("old-salt")
      end
    end

    it "is dropped by a read that could not save it, so no tag looks like it will match later" do
      with_settings_home do
        with_no_key do
          Dir.mkdir(Gori::Paths.redaction_key_file) # neither a file to read nor one to replace
          Gori::Settings.arm_header_tags
          Gori::Redact.salt.should be_empty
          Gori::Settings.arm_redaction.should be_false
          Gori::Redact.salt.should_not be_empty # an asked-for redaction still runs, and says so
        end
      end
    end

    it "survives a factory reset, so artifacts already written keep correlating" do
      with_settings_home(%({"redaction":{"salt":"old-salt","active":"gone"}})) do
        Gori::Settings.reset_to_factory
        Gori::Settings.redaction_active.should eq ""
        Gori::Settings.save
        JSON.parse(File.read(Gori::Settings.path))["redaction"]["salt"].as_s.should eq "old-salt"
      end
      with_settings_home do
        with_no_key do
          Gori::Settings.arm_redaction
          made = Gori::Redact.salt
          Gori::Settings.reset_to_factory
          Gori::Settings.save
          File.read(Gori::Paths.redaction_key_file).should eq made
        end
      end
    end
  end

  it "is visible to the one resolver, which is what names the alternatives" do
    # `Redact::Policy` with no store is how a --global CRUD verb looks a profile up, so there is
    # one lookup and one "no such profile" sentence rather than a near-copy per scope.
    with_settings_home do
      Gori::Settings.redaction_profiles = [Gori::Redact::Profile.new("mine", json_fields: ["a"])]
      Gori::Redact::Policy.profile(nil, "mine").not_nil!.json_fields.should eq ["a"]
      Gori::Redact::Policy.profile(nil, "nope").should be_nil
      err = Gori::Redact::Policy.unknown(nil, "nope")
      err.should contain "mine"
      err.should contain "default"
    end
  end
end
