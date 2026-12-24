require "../spec_helper"

module Gori::CLI
  def self.settings_dry_run_for_spec(profile : String) : Nil
    run_settings_import([profile, "--dry-run"])
  end

  def self.settings_diff_for_spec(root : JSON::Any, only : Array(String)? = nil)
    output = IO::Memory.new
    warnings = IO::Memory.new
    run_settings_diff(root, only, false, output, warnings)
    {output.to_s, warnings.to_s}
  end
end

describe "gori settings import --dry-run" do
  it "leaves a corrupt local file and its previous backup untouched without --diff" do
    previous = Gori::Settings.path_override
    dir = File.tempname("gori-dry-run")
    Dir.mkdir_p(dir)
    path = File.join(dir, "settings.json")
    profile = File.join(dir, "profile.json")
    Gori::Settings.path_override = path
    File.write(path, "{broken")
    File.write("#{path}.corrupt", "previous backup")
    File.write(profile, "{}")
    Gori::CLI.settings_dry_run_for_spec(profile)
    File.read(path).should eq("{broken")
    File.read("#{path}.corrupt").should eq("previous backup")
  ensure
    Gori::Settings.path_override = previous
    Gori::Settings.load
    FileUtils.rm_rf(dir) if dir
  end
end

describe "gori settings import --dry-run --diff" do
  it "hides command text, destinations, unknown keys and token prefixes on both streams" do
    previous = Gori::Settings.path_override
    prefix = Gori::Settings.env_prefix
    syntax = Gori::Settings.env_syntax
    dir = File.tempname("gori-diff")
    Dir.mkdir_p(dir)
    path = File.join(dir, "settings.json")
    Gori::Settings.path_override = path
    local = %({"env":{"prefix":"PRIVATE_LOCAL","syntax":"bare"}})
    File.write(path, local)
    root = JSON.parse(<<-JSON
      {
        "env":{"prefix":"PRIVATE_NEW","syntax":"namespaced"},
        "editor":{"command":"PRIVATE_COMMAND"},
        "network":{"bind_host":"PRIVATE_HOST"},
        "PRIVATE_UNKNOWN":true
      }
      JSON
    )
    output, warnings = Gori::CLI.settings_diff_for_spec(root)
    output.should contain("editor.command  changed (values hidden)")
    warnings.should contain("token grammar")
    warnings.should contain("--allow-commands")
    warnings.should contain("network exposure")
    warnings.should contain("unrecognised")
    (output + warnings).should_not contain("PRIVATE")
    _, filtered = Gori::CLI.settings_diff_for_spec(root, ["theme"])
    filtered.should be_empty
    File.read(path).should eq(local)
    File.write(path, "{broken")
    _, degraded = Gori::CLI.settings_diff_for_spec(root)
    degraded.should contain("DEFAULTS")
    Dir.children(dir).should eq(["settings.json"])
    File.read(path).should eq("{broken")
  ensure
    Gori::Settings.path_override = previous
    Gori::Settings.env_prefix = prefix if prefix
    Gori::Settings.env_syntax = syntax if syntax
    Gori::Settings.load
    FileUtils.rm_rf(dir) if dir
  end
end
