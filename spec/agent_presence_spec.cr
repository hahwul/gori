require "./spec_helper"
require "../src/gori/agent_presence"
require "file_utils"

private def with_project(&)
  root = File.tempname("gori-agent-presence")
  begin
    registry = Gori::ProjectRegistry.new(root)
    yield registry, registry.create("target")
  ensure
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def announce(db_path : String, client : String? = "claude-code",
                     version : String? = "1.0", read_only : Bool = false,
                     source : String? = "workspace-created") : Gori::AgentPresence
  Gori::AgentPresence.announce(db_path, client: client, client_version: version,
    read_only: read_only, selection_source: source).not_nil!
end

# Does chmod actually bite here? Root (and some CI filesystems) ignore it, and the
# unwritable-directory example would then assert a failure that cannot happen.
private def mode_enforced?(dir : String) : Bool
  probe = File.join(dir, ".gori-perm-probe")
  File.write(probe, "x")
  File.delete?(probe)
  false
rescue
  true
end

# `gori mcp` attached to a project is invisible today — no lock names its holder, no file says
# an agent is there. AgentPresence is the flock+sidecar marker the TUI and picker read (#815):
# the flock is the truth about liveness (SIGKILL frees it, an ensure never runs), the JSON is
# decoration.
describe Gori::AgentPresence do
  it "announces one live entry with the fields it was given" do
    with_project do |_registry, project|
      presence = announce(project.db_path, client: "claude-code", version: "2.1.0",
        read_only: false, source: "workspace-created")
      begin
        entries = Gori::AgentPresence.live(project.db_path)
        entries.size.should eq(1)
        e = entries.first
        e.kind.should eq(Gori::AgentPresence::KIND_MCP)
        e.client.should eq("claude-code")
        e.client_version.should eq("2.1.0")
        e.pid.should eq(Process.pid.to_i64)
        e.read_only.should be_false
        e.selection_source.should eq("workspace-created")
        e.attached_at.should_not be_nil
        # Keyed beside the database, like the open lock — the picker only ever has paths.
        File.dirname(e.path).should eq("#{Gori::Paths.real_file(project.db_path)}.agents")
      ensure
        presence.close
      end
    end
  end

  # The TUI polls every 750 ms and resolves the directory once (a realpath per poll blocked
  # its loop under disk contention), so `live` must read the directory it is handed.
  it "reads a pre-resolved marker directory the same as the one it resolves" do
    with_project do |_registry, project|
      presence = announce(project.db_path)
      begin
        dir = Gori::AgentPresence.dir_for(project.db_path)
        Gori::AgentPresence.live(project.db_path, dir: dir).map(&.path)
          .should eq(Gori::AgentPresence.live(project.db_path).map(&.path))
        Gori::AgentPresence.live(project.db_path, dir: "#{dir}-elsewhere").should be_empty
      ensure
        presence.close
      end
    end
  end

  it "close removes the marker and empties live" do
    with_project do |_registry, project|
      presence = announce(project.db_path)
      path = Gori::AgentPresence.live(project.db_path).first.path
      presence.close
      Gori::AgentPresence.live(project.db_path).should be_empty
      File.exists?(path).should be_false
      presence.close # idempotent — release_presence and a server ensure may both run
    end
  end

  it "stacks two attachments oldest-first, and one close leaves the other" do
    with_project do |_registry, project|
      a = announce(project.db_path, client: "first")
      sleep 5.milliseconds # attached_at_ms has millisecond grain; keep the order observable
      b = announce(project.db_path, client: "second")
      begin
        Gori::AgentPresence.live(project.db_path).map(&.client).should eq(["first", "second"])
        a.close
        Gori::AgentPresence.live(project.db_path).map(&.client).should eq(["second"])
      ensure
        a.close
        b.close
      end
      Gori::AgentPresence.live(project.db_path).should be_empty
    end
  end

  it "sweeps a marker whose owner is gone" do
    with_project do |_registry, project|
      # A SIGKILL'd server leaves exactly this: a well-formed JSON file with no lock held.
      # The file's existence must never read as presence — only a held flock does.
      dir = Gori::AgentPresence.dir_for(project.db_path)
      Dir.mkdir_p(dir)
      stale = File.join(dir, "99999-deadbeef.json")
      File.write(stale, {kind: "mcp", client: "ghost", pid: 99999_i64}.to_json)
      Gori::AgentPresence.live(project.db_path).should be_empty
      File.exists?(stale).should be_false # swept, so the dir cannot fill with corpses
    end
  end

  it "counts live attachments without reading their bodies, and sweeps stale ones too" do
    with_project do |_registry, project|
      # The picker's cheaper probe: same liveness + stale sweep as `live`, no body parse.
      Gori::AgentPresence.count(project.db_path).should eq(0)
      a = announce(project.db_path, client: "first")
      b = announce(project.db_path, client: "second")
      begin
        Gori::AgentPresence.count(project.db_path).should eq(2)
        # A corrupt body still COUNTS — the lock, not the JSON, is what says someone is here.
        File.write(Gori::AgentPresence.live(project.db_path).first.path, "{ not json")
        Gori::AgentPresence.count(project.db_path).should eq(2)
      ensure
        a.close
        b.close
      end
      # And it sweeps a dead marker just like `live` does.
      dir = Gori::AgentPresence.dir_for(project.db_path)
      stale = File.join(dir, "99999-deadbeef.json")
      File.write(stale, {kind: "mcp", pid: 99999_i64}.to_json)
      Gori::AgentPresence.count(project.db_path).should eq(0)
      File.exists?(stale).should be_false
    end
  end

  it "ignores dot-prefixed temp files without sweeping them" do
    with_project do |_registry, project|
      dir = Gori::AgentPresence.dir_for(project.db_path)
      Dir.mkdir_p(dir)
      tmp = File.join(dir, ".12345-abcd.json.tmp")
      File.write(tmp, "half-written")
      Gori::AgentPresence.live(project.db_path).should be_empty
      File.exists?(tmp).should be_true # in-flight — its writer still has it
    end
  end

  it "reads a corrupted live marker as attached-but-unnamed" do
    with_project do |_registry, project|
      presence = announce(project.db_path, client: "claude-code")
      begin
        # flock is advisory: anyone can truncate the body out from under the holder. The
        # lock still says someone is here, so the row demotes to nameless, never to absent.
        path = Gori::AgentPresence.live(project.db_path).first.path
        File.write(path, "{ not json")
        entries = Gori::AgentPresence.live(project.db_path)
        entries.size.should eq(1)
        entries.first.client.should be_nil
      ensure
        presence.close
      end
    end
  end

  it "update rewrites the body in place, keeping the same marker file" do
    with_project do |_registry, project|
      # The handshake arrives AFTER the bind announces, so the name is filled in later. It
      # must not go through a temp+rename — that swaps the inode and the flock stays on the
      # old one, leaving the visible file unlocked (a reader would sweep it as stale).
      presence = announce(project.db_path, client: nil, version: nil)
      begin
        before = Gori::AgentPresence.live(project.db_path).first
        before.client.should be_nil
        presence.update("claude-code", "9.9")
        after = Gori::AgentPresence.live(project.db_path).first
        after.client.should eq("claude-code")
        after.client_version.should eq("9.9")
        after.path.should eq(before.path)
      ensure
        presence.close
      end
    end
  end

  it "keys on the canonicalized database, so two spellings share one marker directory" do
    posix_only!("File.symlink needs Developer Mode")
    real = File.tempname("gori-agents-real")
    link = File.tempname("gori-agents-link")
    Dir.mkdir_p(File.join(real, "projects", "api"))
    File.symlink(real, link)
    begin
      through_link = File.join(link, "projects", "api", Gori::Project::DB_FILE)
      through_real = File.join(real, "projects", "api", Gori::Project::DB_FILE)
      # `--db` takes what the operator typed; the registry builds from `$GORI_HOME` as given.
      # One database with two marker dirs means a TUI probing the wrong one shows no agent.
      presence = announce(through_link)
      begin
        Gori::AgentPresence.dir_for(through_link).should eq(Gori::AgentPresence.dir_for(through_real))
        Gori::AgentPresence.live(through_real).size.should eq(1)
      ensure
        presence.close
      end
      Gori::AgentPresence.live(through_real).should be_empty
    ensure
      File.delete?(link)
      FileUtils.rm_rf(real)
    end
  end

  it "degrades to no marker on an unwritable directory instead of raising" do
    with_project do |_registry, project|
      # A `--db` under a directory gori cannot write must not kill the MCP server — presence
      # is decoration, the session is the product.
      File.chmod(project.dir, 0o500)
      begin
        if mode_enforced?(project.dir)
          Gori::AgentPresence.announce(project.db_path, client: "c", client_version: nil,
            read_only: false, selection_source: nil).should be_nil
          Gori::AgentPresence.live(project.db_path).should be_empty
        end
      ensure
        File.chmod(project.dir, 0o700) rescue nil
      end
    end
  end

  # `count?` is for a caller that acts on the number, so "cannot tell" is nil, never 0.
  it "counts with count?, and answers nil where it cannot look" do
    Gori::AgentPresence.count?(":memory:").should be_nil
    Gori::AgentPresence.count?("").should be_nil
    with_project do |_registry, project|
      Gori::AgentPresence.count?(project.db_path, kind: Gori::AgentPresence::KIND_TUI).should eq(0)
      window = Gori::AgentPresence.announce(project.db_path, client: "gori tui",
        client_version: nil, read_only: false, selection_source: nil,
        kind: Gori::AgentPresence::KIND_TUI).not_nil!
      begin
        Gori::AgentPresence.count?(project.db_path, kind: Gori::AgentPresence::KIND_TUI).should eq(1)
      ensure
        window.close
      end
    end
  end

  # A marker listed and then gone before it could be opened (a window closing, a peer's
  # sweep) is not live, which is an answer: `count?` must not turn it into "cannot tell".
  # A dangling symlink holds that listed-but-unopenable state still for the spec.
  it "counts a marker that vanished after the listing as gone, not unsure" do
    posix_only!("File.symlink needs Developer Mode")
    with_project do |_registry, project|
      window = Gori::AgentPresence.announce(project.db_path, client: "gori tui",
        client_version: nil, read_only: false, selection_source: nil,
        kind: Gori::AgentPresence::KIND_TUI).not_nil!
      begin
        dir = Gori::AgentPresence.dir_for(project.db_path, Gori::AgentPresence::KIND_TUI)
        File.symlink(File.join(dir, "gone-target"), File.join(dir, "1-deadbeef.json"))
        Gori::AgentPresence.count?(project.db_path, kind: Gori::AgentPresence::KIND_TUI).should eq(1)
      ensure
        window.close
      end
    end
  end

  # A `--db` in a folder somebody else packed can carry a marker directory that is a link. The
  # sweep used to delete every unlocked `*.json` in whatever it pointed at.
  it "never sweeps through a linked marker directory, and says it cannot tell" do
    posix_only!("File.symlink needs Developer Mode")
    with_project do |_registry, project|
      victim = File.join(File.dirname(project.dir), "victim")
      Dir.mkdir_p(victim)
      # The second one is named like a marker, so only the directory check can save it.
      kept = {"package.json", "4242-0123abcd.json"}.map { |name| File.join(victim, name) }
      kept.each { |path| File.write(path, "{}") }
      {Gori::AgentPresence::KIND_MCP, Gori::AgentPresence::KIND_TUI}.each do |kind|
        File.symlink(victim, Gori::AgentPresence.dir_for(project.db_path, kind))
        Gori::AgentPresence.live(project.db_path, kind).should be_empty
        Gori::AgentPresence.count(project.db_path, kind).should eq(0)
        Gori::AgentPresence.live?(project.db_path, kind).should be_nil
        Gori::AgentPresence.count?(project.db_path, kind).should be_nil
        Gori::AgentPresence.announce(project.db_path, client: "c", client_version: nil,
          read_only: false, selection_source: nil, kind: kind).should be_nil
      end
      Dir.children(victim).sort!.should eq(kept.map { |path| File.basename(path) }.to_a.sort!)
    end
  end

  it "sweeps only files named the way a marker is" do
    with_project do |_registry, project|
      dir = Gori::AgentPresence.dir_for(project.db_path)
      Dir.mkdir_p(dir)
      others = {"settings.json", "1.json", "12-abc.json", "12-0123abcde.json", "x12-0123abcd.json", "12-0123ABCD.json"}
      others.each { |name| File.write(File.join(dir, name), "{}") }
      Gori::AgentPresence.count?(project.db_path).should eq(0)
      others.each { |name| File.exists?(File.join(dir, name)).should be_true }
    end
  end

  it "skips a link or a FIFO under a marker's name, and still counts the live one" do
    posix_only!("mkfifo")
    with_project do |_registry, project|
      presence = announce(project.db_path)
      begin
        dir = Gori::AgentPresence.dir_for(project.db_path)
        target = File.join(project.dir, "victim.txt")
        File.write(target, "keep me")
        link, fifo = File.join(dir, "1-deadbeef.json"), File.join(dir, "2-deadbeef.json")
        File.symlink(target, link)
        Process.run("mkfifo", [fifo]).success?.should be_true
        # Both ends held here, so the open under test cannot block either way.
        File.open(fifo, "r+") do
          Gori::AgentPresence.count?(project.db_path).should eq(1)
          Gori::AgentPresence.live?(project.db_path).not_nil!.map(&.client).should eq(["claude-code"])
        end
        File.info?(link, follow_symlinks: false).should_not be_nil # not gori's to remove
        File.read(target).should eq("keep me")
      ensure
        presence.close
      end
    end
  end

  it "answers nothing for :memory: and the empty path" do
    Gori::AgentPresence.announce(":memory:", client: "c", client_version: nil,
      read_only: false, selection_source: nil).should be_nil
    Gori::AgentPresence.live(":memory:").should be_empty
    Gori::AgentPresence.announce("", client: "c", client_version: nil,
      read_only: false, selection_source: nil).should be_nil
    Gori::AgentPresence.live("").should be_empty
  end
end

# A gori TUI window announces itself with the same mechanism (#1091), so `get_current_context`
# can tell an agent whether the selection it is relaying belongs to a window still on screen.
# The kind lives in the DIRECTORY, not in the body, and these examples are why.
describe "TUI window presence" do
  it "lands in its own directory, invisible to every `mcp` reader" do
    with_project do |_registry, project|
      window = Gori::AgentPresence.announce(project.db_path, client: "gori tui",
        client_version: "1.0", read_only: false, selection_source: nil,
        kind: Gori::AgentPresence::KIND_TUI, holds_capture: true).not_nil!
      begin
        # The project picker's `mcp×N` chip and the TUI's own `mcp:` chip both read the
        # default kind on the render path. A window counted there would be the TUI reporting
        # itself as an attached agent.
        Gori::AgentPresence.count(project.db_path).should eq(0)
        Gori::AgentPresence.live(project.db_path).should be_empty

        windows = Gori::AgentPresence.live(project.db_path, kind: Gori::AgentPresence::KIND_TUI)
        windows.size.should eq(1)
        windows.first.kind.should eq(Gori::AgentPresence::KIND_TUI)
        windows.first.client.should eq("gori tui")
        windows.first.holds_capture.should be_true
        windows.first.pid.should eq(Process.pid.to_i64)
      ensure
        window.close
      end
      Gori::AgentPresence.live(project.db_path, kind: Gori::AgentPresence::KIND_TUI).should be_empty
    end
  end

  it "keeps an `mcp` marker out of the window listing, and vice versa" do
    with_project do |_registry, project|
      agent = announce(project.db_path, client: "claude-code")
      window = Gori::AgentPresence.announce(project.db_path, client: "gori tui",
        client_version: nil, read_only: false, selection_source: nil,
        kind: Gori::AgentPresence::KIND_TUI).not_nil!
      begin
        Gori::AgentPresence.live(project.db_path).map(&.client).should eq(["claude-code"])
        Gori::AgentPresence.live(project.db_path,
          kind: Gori::AgentPresence::KIND_TUI).map(&.client).should eq(["gori tui"])
      ensure
        window.close
        agent.close
      end
    end
  end

  it "reads an unparseable window body as a WINDOW — the directory decides, not the body" do
    with_project do |_registry, project|
      window = Gori::AgentPresence.announce(project.db_path, client: "gori tui",
        client_version: nil, read_only: false, selection_source: nil,
        kind: Gori::AgentPresence::KIND_TUI).not_nil!
      begin
        path = Gori::AgentPresence.live(project.db_path,
          kind: Gori::AgentPresence::KIND_TUI).first.path
        File.write(path, "{ not json")
        entry = Gori::AgentPresence.live(project.db_path,
          kind: Gori::AgentPresence::KIND_TUI).first
        # The LOCK said someone is here. Falling back to `mcp` (the pre-#1091 default) would
        # make a half-written marker a window this process then reports as absent.
        entry.kind.should eq(Gori::AgentPresence::KIND_TUI)
        entry.client.should be_nil
      ensure
        window.close
      end
    end
  end

  it "follows the capture lock in place, keeping the same marker file" do
    with_project do |_registry, project|
      # `c` moves capture between windows mid-session, so the bit cannot be fixed at announce
      # time — and it must not be rewritten via temp+rename, which would swap the inode and
      # leave the flock guarding a file no reader can reach (see `update`).
      window = Gori::AgentPresence.announce(project.db_path, client: "gori tui",
        client_version: nil, read_only: false, selection_source: nil,
        kind: Gori::AgentPresence::KIND_TUI, holds_capture: false).not_nil!
      begin
        before = Gori::AgentPresence.live(project.db_path, kind: Gori::AgentPresence::KIND_TUI).first
        before.holds_capture.should be_false
        window.update_capture(true)
        after = Gori::AgentPresence.live(project.db_path, kind: Gori::AgentPresence::KIND_TUI).first
        after.holds_capture.should be_true
        after.path.should eq(before.path)
      ensure
        window.close
      end
    end
  end

  it "refuses an unknown kind instead of quietly filing it under .agents" do
    # The directory split is what makes the three confusions in the class comment impossible.
    # A ternary's else-branch would make the mapping total: a typo or a future third kind
    # would land in `.agents`, be folded into the picker's `mcp×N` chip, and be invisible to
    # the TUI filter.
    expect_raises(ArgumentError, /unknown marker kind/) do
      Gori::AgentPresence.dir_for("/tmp/x/gori.db", "TUI")
    end
  end

  it "reports `holds_capture` as nil on an agent marker, which never claims one" do
    with_project do |_registry, project|
      agent = announce(project.db_path)
      begin
        # nil is "not reported", and it has to stay distinguishable from `false` ("this window
        # is attached and is NOT the capture holder").
        Gori::AgentPresence.live(project.db_path).first.holds_capture.should be_nil
      ensure
        agent.close
      end
    end
  end
end

# The reach answer `reply_to_operator` and `gori run notify` share (#1323).
describe Gori::AgentPresence, ".tui_windows? / .tui_json" do
  it "reports unknown when a file occupies the window marker directory" do
    with_project do |_registry, project|
      db_path = project.db_path
      Gori::AgentPresence.tui_windows?(db_path).should eq(0)

      marker_dir = Gori::AgentPresence.dir_for(db_path, Gori::AgentPresence::KIND_TUI)
      File.write(marker_dir, "not a marker directory")

      Gori::AgentPresence.tui_windows?(db_path).should be_nil
      Gori::AgentPresence.count(db_path, kind: Gori::AgentPresence::KIND_TUI).should eq(0)
    end
  end

  it "cannot tell without a path, and says so rather than guessing 0" do
    Gori::AgentPresence.tui_windows?(nil).should be_nil
    Gori::AgentPresence.tui_windows?("").should be_nil
    JSON.parse(JSON.build { |j| Gori::AgentPresence.tui_json(j, nil) }).should eq(JSON.parse(%({"unknown":true})))
    JSON.parse(JSON.build { |j| Gori::AgentPresence.tui_json(j, 2) }).should eq(JSON.parse(%({"live":true,"windows":2})))
    JSON.parse(JSON.build { |j| Gori::AgentPresence.tui_json(j, 0) }).should eq(JSON.parse(%({"live":false,"windows":0})))
  end
end
