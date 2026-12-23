require "../support/settings"
require "file_utils"

# `Settings.mcp_channels` — whether `gori mcp` declares the `claude/channel` capability and
# pushes "Tell the agent…" messages straight into an attached Claude Code session, on top of
# the inbox-socket and operator_messages poll layers that always run. See
# src/gori/settings/mcp.cr for why this defaults OFF.
private def with_mcp_home(&)
  dir = File.tempname("gori-mcp-settings")
  Dir.mkdir_p(dir)
  prev_home = ENV["GORI_HOME"]?
  prev_cfg = ENV["GORI_CONFIG"]?
  prev_channels = Gori::Settings.mcp_channels?
  prev_usage_log = Gori::Settings.mcp_usage_log?
  prev_denied = Gori::Settings.mcp_denied_permissions
  prev_asked = Gori::Settings.mcp_asked_permissions
  prev_disabled_features = Gori::Settings.mcp_disabled_features
  begin
    ENV["GORI_HOME"] = dir
    ENV.delete("GORI_CONFIG")
    Gori::Settings.path_override = nil
    Gori::Settings.mcp_channels = Gori::Settings::DEFAULT_MCP_CHANNELS
    Gori::Settings.mcp_usage_log = Gori::Settings::DEFAULT_MCP_USAGE_LOG
    Gori::Settings.mcp_denied_permissions = Set(String).new
    Gori::Settings.mcp_asked_permissions = Gori::Settings::DEFAULT_MCP_ASKED_PERMISSIONS.dup
    Gori::Settings.mcp_disabled_features = Set(String).new
    yield dir
  ensure
    Gori::Settings.path_override = nil
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    prev_cfg ? (ENV["GORI_CONFIG"] = prev_cfg) : ENV.delete("GORI_CONFIG")
    Gori::Settings.mcp_channels = prev_channels
    Gori::Settings.mcp_usage_log = prev_usage_log
    Gori::Settings.mcp_denied_permissions = prev_denied
    Gori::Settings.mcp_asked_permissions = prev_asked
    Gori::Settings.mcp_disabled_features = prev_disabled_features
    FileUtils.rm_rf(dir)
  end
end

describe "Settings mcp section" do
  describe "parse_mcp" do
    it "is tolerant of an absent section — keeps the current value" do
      with_mcp_home do
        Gori::Settings.mcp_channels = true
        Gori::Settings.import_document(%({"theme":"goriday"}))
        Gori::Settings.mcp_channels?.should be_true
      end
    end

    it "is tolerant of a non-object section — keeps the current value" do
      with_mcp_home do
        Gori::Settings.mcp_channels = true
        Gori::Settings.import_document(%({"mcp":"nope"}))
        Gori::Settings.mcp_channels?.should be_true
      end
    end

    it "is tolerant of a non-bool channels value — keeps the current value" do
      with_mcp_home do
        Gori::Settings.mcp_channels = true
        Gori::Settings.import_document(%({"mcp":{"channels":"yes"}}))
        Gori::Settings.mcp_channels?.should be_true
      end
    end

    it "reads channels: true" do
      with_mcp_home do
        Gori::Settings.import_document(%({"mcp":{"channels":true}}))
        Gori::Settings.mcp_channels?.should be_true
      end
    end

    # load_bool, not a plain `||` — a stored `false` must survive, not resurrect the prior
    # in-memory value (which a naive `|| current` would do, since false is falsy).
    it "a stored false survives a reload, even from a prior true" do
      with_mcp_home do
        Gori::Settings.mcp_channels = true
        Gori::Settings.save.should be_true
        Gori::Settings.import_document(%({"mcp":{"channels":false}}))
        Gori::Settings.mcp_channels?.should be_false
        Gori::Settings.load
        Gori::Settings.mcp_channels?.should be_false
      end
    end
  end

  describe "serialize_mcp" do
    it "omits the mcp section entirely at the factory default" do
      with_mcp_home do
        Gori::Settings.document_keys.should_not contain("mcp")
      end
    end

    it "writes the section once channels is non-default" do
      with_mcp_home do
        Gori::Settings.mcp_channels = true
        Gori::Settings.document_keys.should contain("mcp")
        JSON.parse(Gori::Settings.export_document(["mcp"])).as_h["mcp"].as_h["channels"].as_bool.should be_true
      end
    end

    it "denies a known group whose switch is not a real boolean" do
      with_mcp_home do |dir|
        File.write(File.join(dir, "settings.json"),
          %({"mcp_permissions":{"send":"false","intercept":0,"write":true,"custom":"x"}}))
        Gori::Settings.load
        Gori::Settings.mcp_permission_state("send").should eq("off")
        Gori::Settings.mcp_permission_state("intercept").should eq("off")
        Gori::Settings.mcp_permission_state("write").should eq("on")
        Gori::Settings.mcp_denied_permissions.should_not contain("custom")
      end
    end

    it "round-trips through save/load" do
      with_mcp_home do
        Gori::Settings.mcp_channels = true
        Gori::Settings.save.should be_true
        Gori::Settings.mcp_channels = Gori::Settings::DEFAULT_MCP_CHANNELS
        Gori::Settings.load
        Gori::Settings.mcp_channels?.should be_true
      end
    end
  end

  describe "reset_mcp" do
    it "restores the factory default and drops the key from the file" do
      with_mcp_home do
        Gori::Settings.mcp_channels = true
        Gori::Settings.save.should be_true
        Gori::Settings.reset_to_factory.should eq(Gori::Settings::ResetResult::Saved)
        Gori::Settings.mcp_channels?.should eq(Gori::Settings::DEFAULT_MCP_CHANNELS)
        Gori::Settings.document_keys.should_not contain("mcp")
      end
    end
  end

  # Preferences › AI › MCP permissions. Every group is allowed by default and the file records
  # only the denials, in a section of its own, so a default install writes nothing.
  # `mcp.usage_log` — whether `gori mcp` keeps `MCP::UsageLog`. Opt-in: a default install
  # writes neither the key nor the file.
  describe "usage_log" do
    it "is off by default and absent from a default document" do
      with_mcp_home do
        Gori::Settings.mcp_usage_log?.should be_false
        Gori::Settings.save.should be_true
        Gori::Settings.document_keys.should_not contain("mcp")
      end
    end

    it "is switched on by the stored key, and a stored false is not resurrected" do
      with_mcp_home do
        Gori::Settings.import_document(%({"mcp":{"usage_log":true}}))
        Gori::Settings.mcp_usage_log?.should be_true
        Gori::Settings.import_document(%({"mcp":{"usage_log":false}}))
        Gori::Settings.mcp_usage_log?.should be_false
      end
    end

    it "keeps the current value for a non-bool, and leaves channels alone" do
      with_mcp_home do
        Gori::Settings.mcp_usage_log = true
        Gori::Settings.import_document(%({"mcp":{"usage_log":"yes"}}))
        Gori::Settings.mcp_usage_log?.should be_true
        Gori::Settings.mcp_channels?.should be_false
      end
    end

    it "round-trips through save/load beside channels" do
      with_mcp_home do
        Gori::Settings.mcp_usage_log = true
        Gori::Settings.save.should be_true
        section = JSON.parse(Gori::Settings.export_document(["mcp"])).as_h["mcp"].as_h
        section["usage_log"].as_bool.should be_true
        section["channels"].as_bool.should be_false
        Gori::Settings.mcp_usage_log = false
        Gori::Settings.load
        Gori::Settings.mcp_usage_log?.should be_true
      end
    end

    it "goes back to off on a factory reset" do
      with_mcp_home do
        Gori::Settings.mcp_usage_log = true
        Gori::Settings.save.should be_true
        Gori::Settings.reset_to_factory.should eq(Gori::Settings::ResetResult::Saved)
        Gori::Settings.mcp_usage_log?.should be_false
        Gori::Settings.document_keys.should_not contain("mcp")
      end
    end
  end

  describe "permissions" do
    it "allows every group but scope by default, asks for scope, and writes nothing for it" do
      with_mcp_home do
        Gori::Settings::MCP_PERMISSIONS.map { |p| Gori::Settings.mcp_permission_state(p.key) }
          .should eq(%w[on on on ask on on])
        Gori::Settings.document_keys.should_not contain("mcp_permissions")
      end
    end

    # The fence is the operator's to move, so `scope` is the one group an absent key does not
    # switch on: a file that never named it asks, and on is written.
    it "reads an absent scope as ask and writes scope on as true" do
      with_mcp_home do |dir|
        path = File.join(dir, "settings.json")
        ["{}", %({"mcp_permissions":{}}), %({"mcp_permissions":{"send":false}})].each do |doc|
          File.write(path, doc)
          Gori::Settings.load
          Gori::Settings.mcp_permission_state("scope").should eq("ask")
          Gori::Settings.mcp_enforced_denials[1].should eq(Set{"scope"})
        end
        Gori::Settings.set_mcp_permission_state("send", "on")
        Gori::Settings.set_mcp_permission_state("scope", "on")
        Gori::Settings.save.should be_true
        JSON.parse(File.read(path))["mcp_permissions"].as_h.should eq({"scope" => JSON::Any.new(true)})
        Gori::Settings.set_mcp_permission_state("scope", "off")
        Gori::Settings.load
        Gori::Settings.mcp_permission_state("scope").should eq("on")
        Gori::Settings.mcp_enforced_denials.should eq({Set(String).new, Set(String).new, nil})
      end
    end

    # Its own top-level section: the save merge reconciles whole sections, so sharing `mcp`
    # with `channels` let a window that toggled Channel delivery write back stale denials.
    it "writes only the denied groups, in their own section apart from channels" do
      with_mcp_home do
        Gori::Settings.set_mcp_permission_state("send", "off")
        Gori::Settings.document_keys.should contain("mcp_permissions")
        Gori::Settings.document_keys.should_not contain("mcp")
        perms = JSON.parse(Gori::Settings.export_document(["mcp_permissions"]))["mcp_permissions"].as_h
        perms.should eq({"send" => JSON::Any.new(false), "scope" => JSON::Any.new("ask")})
      end
    end

    it "keeps another window's denials when this one saves only channels" do
      with_mcp_home do |dir|
        Gori::Settings.save.should be_true # base: nothing denied
        path = File.join(dir, "settings.json")
        File.write(path, %({"mcp_permissions":{"send":false}}))
        Gori::Settings.mcp_channels = true
        Gori::Settings.save.should be_true
        on_disk = JSON.parse(File.read(path))
        on_disk["mcp_permissions"]["send"].as_bool.should be_false
        on_disk["mcp"]["channels"].as_bool.should be_true
      end
    end

    it "round-trips through save/load" do
      with_mcp_home do
        Gori::Settings.set_mcp_permission_state("intercept", "off")
        Gori::Settings.save.should be_true
        Gori::Settings.mcp_denied_permissions = Set(String).new
        Gori::Settings.load
        Gori::Settings.mcp_permission_state("intercept").should eq("off")
        Gori::Settings.mcp_permission_state("send").should eq("on")
      end
    end

    it "treats the section as the whole set: a key it no longer names is allowed again" do
      with_mcp_home do
        Gori::Settings.set_mcp_permission_state("send", "off")
        Gori::Settings.import_document(%({"mcp_permissions":{"write":false,"send":true}}))
        Gori::Settings.mcp_permission_state("send").should eq("on")
        Gori::Settings.mcp_permission_state("write").should eq("off")
      end
    end

    # `scope` was split out of `write` after both had shipped, so a file written before the
    # split must not read as "scope allowed" — and a save from here must keep `write` off
    # with `scope` on from reading back as both off.
    it "reads a pre-split write:false as scope denied, and round-trips write off with scope on" do
      with_mcp_home do
        Gori::Settings.import_document(%({"mcp_permissions":{"write":false}}))
        Gori::Settings.mcp_permission_state("scope").should eq("off")
        Gori::Settings.set_mcp_permission_state("scope", "on")
        doc = Gori::Settings.export_document(["mcp_permissions"])
        Gori::Settings.mcp_denied_permissions = Set(String).new
        Gori::Settings.import_document(doc)
        Gori::Settings.mcp_permission_state("write").should eq("off")
        Gori::Settings.mcp_permission_state("scope").should eq("on")
      end
    end

    it "keeps the current set for an absent or non-object section" do
      with_mcp_home do
        Gori::Settings.set_mcp_permission_state("send", "off")
        Gori::Settings.import_document(%({"mcp":{"channels":true}}))
        Gori::Settings.mcp_permission_state("send").should eq("off")
        Gori::Settings.import_document(%({"mcp_permissions":"none"}))
        Gori::Settings.mcp_permission_state("send").should eq("off")
      end
    end

    # A newer gori's group: it grants nothing here, and a save from here must not drop it.
    it "keeps an unknown denied key through a save" do
      with_mcp_home do
        Gori::Settings.import_document(%({"mcp_permissions":{"future":false}}))
        Gori::Settings.mcp_permission_state("future").should eq("off")
        JSON.parse(Gori::Settings.export_document(["mcp_permissions"]))["mcp_permissions"]["future"].as_bool.should be_false
      end
    end

    it "is cleared by the factory reset" do
      with_mcp_home do
        Gori::Settings.set_mcp_permission_state("projects", "off")
        Gori::Settings.save.should be_true
        Gori::Settings.reset_to_factory.should eq(Gori::Settings::ResetResult::Saved)
        Gori::Settings.mcp_denied_permissions.empty?.should be_true
        Gori::Settings.document_keys.should_not contain("mcp_permissions")
      end
    end

    describe "ask (#1585)" do
      it "round-trips the three states through settings.json" do
        with_mcp_home do |dir|
          Gori::Settings.set_mcp_permission_state("send", "ask")
          Gori::Settings.set_mcp_permission_state("projects", "off")
          Gori::Settings.save.should be_true
          JSON.parse(File.read(File.join(dir, "settings.json")))["mcp_permissions"].as_h
            .should eq({"projects" => JSON::Any.new(false), "scope" => JSON::Any.new("ask"), "send" => JSON::Any.new("ask")})
          Gori::Settings.mcp_asked_permissions = Set(String).new
          Gori::Settings.mcp_denied_permissions = Set(String).new
          Gori::Settings.load
          Gori::Settings.mcp_permission_state("send").should eq("ask")
          Gori::Settings.mcp_permission_state("projects").should eq("off")
          Gori::Settings.mcp_permission_state("write").should eq("on")
        end
      end

      # An older gori has no "ask": its rule reads every non-boolean as off, so a downgrade
      # fails closed. `"maybe"` is a string this gori does not know either.
      it "reads a string it does not know as off, as an older gori reads ask" do
        with_mcp_home do
          Gori::Settings.import_document(%({"mcp_permissions":{"send":"maybe","write":"ask"}}))
          Gori::Settings.mcp_permission_state("send").should eq("off")
          Gori::Settings.mcp_permission_state("write").should eq("ask")
        end
      end

      it "keeps scope on beside an asked write across a save and load" do
        with_mcp_home do
          Gori::Settings.set_mcp_permission_state("write", "ask")
          Gori::Settings.set_mcp_permission_state("scope", "on")
          Gori::Settings.save.should be_true
          Gori::Settings.mcp_asked_permissions = Set(String).new
          Gori::Settings.set_mcp_permission_state("scope", "off")
          Gori::Settings.load
          Gori::Settings.mcp_permission_state("write").should eq("ask")
          Gori::Settings.mcp_permission_state("scope").should eq("on")
        end
      end

      it "enforces the asks read in full, and none from a degraded load" do
        with_mcp_home do |dir|
          File.write(File.join(dir, "settings.json"), %({"mcp_permissions":{"exec":"ask"}}))
          Gori::Settings.load
          Gori::Settings.mcp_enforced_denials.should eq({Set(String).new, Set{"exec", "scope"}, nil})
        end
      end
    end

    describe "mcp_enforced_denials" do
      it "is the loaded set when the file was read in full" do
        with_mcp_home do |dir|
          File.write(File.join(dir, "settings.json"), %({"mcp_permissions":{"send":false}}))
          Gori::Settings.load
          Gori::Settings.mcp_enforced_denials.should eq({Set{"send"}, Set{"scope"}, nil})
        end
      end

      # A security switch must not fail open over a file nobody finished reading.
      it "denies every group when the settings file could not be read" do
        with_mcp_home do |dir|
          File.write(File.join(dir, "settings.json"), %({"mcp_permissions": {"send": false))
          Gori::Settings.load
          denied, asked, warning = Gori::Settings.mcp_enforced_denials
          denied.should eq(Gori::Settings::MCP_PERMISSION_KEYS.to_set)
          asked.should be_empty
          warning.not_nil!.should contain("every MCP permission group is off")
        end
      end
    end
  end

  describe "features" do
    it "enables every feature by default and writes nothing for it" do
      with_mcp_home do
        Gori::Settings::MCP_FEATURES.all? { |f| Gori::Settings.mcp_feature_enabled?(f.key) }.should be_true
        Gori::Settings.document_keys.should_not contain("mcp_features")
      end
    end

    it "writes only disabled features, in their own section apart from mcp and mcp_permissions" do
      with_mcp_home do
        Gori::Settings.set_mcp_feature_enabled("jwt", false)
        Gori::Settings.set_mcp_feature_enabled("issues", false)
        Gori::Settings.document_keys.should contain("mcp_features")
        Gori::Settings.document_keys.should_not contain("mcp")
        Gori::Settings.document_keys.should_not contain("mcp_permissions")
        feats = JSON.parse(Gori::Settings.export_document(["mcp_features"]))["mcp_features"].as_h
        feats.should eq({"issues" => JSON::Any.new(false), "jwt" => JSON::Any.new(false)})
      end
    end

    it "keeps another window's disabled features when this one saves only channels or permissions" do
      with_mcp_home do |dir|
        Gori::Settings.save.should be_true
        path = File.join(dir, "settings.json")
        File.write(path, %({"mcp_features":{"jwt":false}}))
        Gori::Settings.mcp_channels = true
        Gori::Settings.set_mcp_permission_state("send", "off")
        Gori::Settings.save.should be_true
        on_disk = JSON.parse(File.read(path))
        on_disk["mcp_features"]["jwt"].as_bool.should be_false
        on_disk["mcp"]["channels"].as_bool.should be_true
        on_disk["mcp_permissions"]["send"].as_bool.should be_false
      end
    end

    it "merges independent feature disables from two windows" do
      with_mcp_home do |dir|
        File.write(File.join(dir, "settings.json"), "{}")
        Gori::Settings.load
        File.write(Gori::Settings.path, %({"mcp_features":{"jwt":false,"future":false}}))

        Gori::Settings.set_mcp_feature_enabled("notes", false)
        Gori::Settings.save.should be_true
        Gori::Settings.load

        Gori::Settings.mcp_disabled_features.should eq(Set{"jwt", "notes", "future"})
      end
    end

    it "keeps a peer disable when re-enabling the last locally disabled feature" do
      with_mcp_home do |dir|
        File.write(File.join(dir, "settings.json"), %({"mcp_features":{"jwt":false}}))
        Gori::Settings.load
        File.write(Gori::Settings.path, %({"mcp_features":{"jwt":false,"notes":false}}))

        Gori::Settings.set_mcp_feature_enabled("jwt", true)
        Gori::Settings.save.should be_true
        Gori::Settings.load

        Gori::Settings.mcp_disabled_features.should eq(Set{"notes"})
      end
    end

    it "round-trips through save/load and treats an object as the whole set" do
      with_mcp_home do
        Gori::Settings.set_mcp_feature_enabled("cookie", false)
        Gori::Settings.save.should be_true
        Gori::Settings.mcp_disabled_features = Set(String).new
        Gori::Settings.load
        Gori::Settings.mcp_feature_enabled?("cookie").should be_false
        Gori::Settings.mcp_feature_enabled?("jwt").should be_true

        Gori::Settings.import_document(%({"mcp_features":{"jwt":false,"cookie":true}}))
        Gori::Settings.mcp_feature_enabled?("cookie").should be_true
        Gori::Settings.mcp_feature_enabled?("jwt").should be_false
      end
    end

    it "fails closed for non-bool values on known features and preserves unknown disabled keys" do
      with_mcp_home do
        Gori::Settings.import_document(%({"mcp_features":{"jwt":"false","issues":0,"notes":true,"future":false,"other":"x"}}))
        Gori::Settings.mcp_feature_enabled?("jwt").should be_false
        Gori::Settings.mcp_feature_enabled?("issues").should be_false
        Gori::Settings.mcp_feature_enabled?("notes").should be_true
        Gori::Settings.mcp_feature_enabled?("future").should be_false
        Gori::Settings.mcp_disabled_features.should_not contain("other")
        JSON.parse(Gori::Settings.export_document(["mcp_features"]))["mcp_features"]["future"].as_bool.should be_false
      end
    end

    it "is cleared by the factory reset" do
      with_mcp_home do
        Gori::Settings.set_mcp_feature_enabled("fuzzer", false)
        Gori::Settings.save.should be_true
        Gori::Settings.reset_to_factory.should eq(Gori::Settings::ResetResult::Saved)
        Gori::Settings.mcp_disabled_features.should be_empty
        Gori::Settings.document_keys.should_not contain("mcp_features")
      end
    end

    # The permission section is the security switch: present and unreadable is not "all on".
    it "fails closed on a malformed permissions section and recovers on the next load" do
      with_mcp_home do |dir|
        path = File.join(dir, "settings.json")
        {"false", "[]", %("off"), "null", "0"}.each do |value|
          File.write(path, %({"mcp_permissions":#{value}}))
          Gori::Settings.load
          denied, asked, warning = Gori::Settings.mcp_enforced_denials
          denied.should eq(Gori::Settings::MCP_PERMISSION_KEYS.to_set)
          asked.should be_empty
          warning.not_nil!.should contain("mcp_permissions must be an object")
        end
        # The degraded path reads the section on its own, and holds it to the same rule.
        File.write(path, %({"mcp_permissions":[],"theme":{"mode":7}}))
        Gori::Settings.load
        Gori::Settings.mcp_enforced_denials[0].should eq(Gori::Settings::MCP_PERMISSION_KEYS.to_set)

        File.write(path, %({"mcp_permissions":{"send":false}}))
        Gori::Settings.load
        Gori::Settings.mcp_enforced_denials.should eq({Set{"send"}, Set{"scope"}, nil})
      end
    end

    it "fails closed on a malformed features section and recovers on the next load" do
      with_mcp_home do |dir|
        path = File.join(dir, "settings.json")
        File.write(path, %({"mcp_features":[]}))
        Gori::Settings.load
        disabled, warning = Gori::Settings.mcp_enforced_disabled_features
        disabled.should eq(Gori::Settings::MCP_FEATURE_KEYS.to_set)
        warning.not_nil!.should contain("mcp_features must be an object")

        File.write(path, %({"mcp_features":{}}))
        Gori::Settings.load
        Gori::Settings.mcp_enforced_disabled_features.should eq({Set(String).new, nil})
      end
    end

    it "fails closed when the settings file could not be read" do
      with_mcp_home do |dir|
        File.write(File.join(dir, "settings.json"), %({"mcp_features": {"jwt": false))
        Gori::Settings.load
        disabled, warning = Gori::Settings.mcp_enforced_disabled_features
        disabled.should eq(Gori::Settings::MCP_FEATURE_KEYS.to_set)
        warning.not_nil!.should contain("every optional MCP feature is off")
      end
    end
  end
end
