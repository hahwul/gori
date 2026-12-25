require "../spec_helper"

private def with_isolated_gori_home(&)
  Dir.tempdir.try do |tmp|
    base = File.join(tmp, "gori-mcp-resolver-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(base)
    old = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = File.join(base, "gori-home")
    begin
      yield base
    ensure
      old ? (ENV["GORI_HOME"] = old) : ENV.delete("GORI_HOME")
    end
  end
end

private def make_git_workspace(base : String, *parts : String) : String
  root = File.join(base, *parts)
  Dir.mkdir_p(File.join(root, ".git"))
  root
end

describe Gori::MCP::ProjectResolver do
  it "isolates an MCP launched in a Git workspace from the globally active TUI project" do
    with_isolated_gori_home do |base|
      Gori::Paths.ensure_dirs
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      active = registry.create("unrelated engagement")
      store = Gori::Store.open(active.db_path)
      store.close
      Gori::Paths.write_active_project(active.db_path)

      workspace = make_git_workspace(base, "src", "zaps-rest")
      nested = File.join(workspace, "internal", "server")
      Dir.mkdir_p(nested)
      selected = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: nested,
        env_db: nil, env_project: nil)

      selected.project_name.should eq("zaps-rest")
      selected.project_slug.should eq("zaps-rest")
      selected.project_id.not_nil!.should match(/\A[0-9a-f]{8}\z/) # stable short id
      selected.workspace_root.should eq(File.realpath(workspace))
      selected.source.should eq("workspace-created")
      selected.db_path.should_not eq(active.db_path)
    end
  end

  it "reuses an exact workspace binding on later launches" do
    with_isolated_gori_home do |base|
      workspace = make_git_workspace(base, "repo")
      first = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: workspace,
        env_db: nil, env_project: nil)
      # The binding is visible before SQLite has created the database, which
      # also closes the startup race between two MCP processes.
      before_open = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: workspace,
        env_db: nil, env_project: nil)
      before_open.db_path.should eq(first.db_path)
      store = Gori::Store.open(first.db_path.not_nil!)
      store.close

      second = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: workspace,
        env_db: nil, env_project: nil)
      second.db_path.should eq(first.db_path)
      second.source.should eq("workspace-binding")
      second.auto_created.should be_false
    end
  end

  it "does not silently adopt an unbound same-name project containing older traffic" do
    with_isolated_gori_home do |base|
      Gori::Paths.ensure_dirs
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      legacy = registry.create("repo")
      store = Gori::Store.open(legacy.db_path)
      store.close
      workspace = make_git_workspace(base, "repo")

      selected = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: workspace,
        env_db: nil, env_project: nil)
      selected.db_path.should_not eq(legacy.db_path)
      selected.project_slug.should eq("repo-2")
      selected.source.should eq("workspace-created")
    end
  end

  it "does not merge two workspaces that share the same basename" do
    with_isolated_gori_home do |base|
      first_root = make_git_workspace(base, "one", "api")
      second_root = make_git_workspace(base, "two", "api")

      first = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: first_root,
        env_db: nil, env_project: nil)
      store = Gori::Store.open(first.db_path.not_nil!)
      store.close
      second = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: second_root,
        env_db: nil, env_project: nil)

      second.db_path.should_not eq(first.db_path)
      second.project_slug.should eq("api-2")
      second.workspace_root.should eq(File.realpath(second_root))

      # Slug identity stays deterministic even though both display names are "api".
      first_by_slug = Gori::MCP::ProjectResolver.resolve(nil, "api", cwd: second_root,
        env_db: nil, env_project: nil)
      first_by_slug.db_path.should eq(first.db_path)

      # --project also resolves by the stable short id, decoupled from the ambiguous
      # "api" display name shared by both workspaces. (Unique-PREFIX matching is
      # covered deterministically with pinned ids in project_registry_spec.)
      first_by_id = Gori::MCP::ProjectResolver.resolve(nil, first.project_id.not_nil!,
        cwd: second_root, env_db: nil, env_project: nil)
      first_by_id.db_path.should eq(first.db_path)
    end
  end

  # #1163: `gori mcp --project NAME` resolves through the same `ProjectRegistry#find`, so a
  # name that addresses two projects is refused (and the CLI entry point then starts
  # unbound with that sentence) rather than binding whichever one the slug pass saw first.
  it "refuses --project naming one project's slug and another project's display name" do
    with_isolated_gori_home do |base|
      Gori::Paths.ensure_dirs
      reg = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      reg.create("Client 2024")
      twin = File.join(Gori::Paths.projects_dir, "client-2024-2")
      Dir.mkdir_p(twin)
      File.write(File.join(twin, Gori::ProjectRegistry::NAME_FILE), "client-2024")
      Gori::Store.open(File.join(twin, Gori::Project::DB_FILE)).close

      expect_raises(Gori::ProjectRegistry::Ambiguous, /client-2024-2/) do
        Gori::MCP::ProjectResolver.resolve(nil, "client-2024", cwd: base, env_db: nil, env_project: nil)
      end
      picked = Gori::MCP::ProjectResolver.resolve(nil, "client-2024-2", cwd: base,
        env_db: nil, env_project: nil)
      picked.db_path.should eq(File.join(twin, Gori::Project::DB_FILE))
    end
  end

  it "uses the active TUI project even with a Git workspace and inherited selectors" do
    with_isolated_gori_home do |base|
      Gori::Paths.ensure_dirs
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      active = registry.create("active")
      store = Gori::Store.open(active.db_path)
      store.close
      Gori::Paths.write_active_project(active.db_path)
      workspace = make_git_workspace(base, "repo")
      other = registry.create("environment")

      [{other.db_path, nil}, {nil, other.name}].each do |(db, name)|
        selected = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: workspace,
          use_active_project: true, env_db: db, env_project: name)
        selected.db_path.should eq(active.db_path)
        selected.source.should eq("active-tui")
      end
    end
  end

  it "starts unbound outside a workspace instead of leaking the MRU project" do
    with_isolated_gori_home do |base|
      Gori::Paths.ensure_dirs
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      mru = registry.create("mru engagement")
      store = Gori::Store.open(mru.db_path)
      store.close
      Gori::Paths.write_active_project(mru.db_path)

      plain_dir = File.join(base, "not-a-repository")
      Dir.mkdir_p(plain_dir)
      selected = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: plain_dir,
        env_db: nil, env_project: nil)
      selected.bound?.should be_false
      selected.db_path.should be_nil
      selected.source.should eq("unbound")
      selected.db_path.should_not eq(mru.db_path)
    end
  end

  it "selects the latest registry project without a marker only on explicit opt-in" do
    with_isolated_gori_home do |base|
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      project = registry.create("Calendar Display")
      plain = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace_project: false,
        env_db: nil, env_project: nil)
      plain.bound?.should be_false
      selected = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, use_active_project: true,
        env_db: nil, env_project: nil)
      selected.source.should eq("mru")
      selected.project_name.should eq(project.name)
      selected.db_path.should eq(project.db_path)
    end
  end

  it "uses registry order to choose among aliases of the same database" do
    with_isolated_gori_home do
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      project = registry.create("Zeta Calendar")
      link = File.join(Gori::Paths.projects_dir, "alpha")
      File.symlink(project.dir, link)
      selected = Gori::MCP::ProjectResolver.resolve(project.db_path, nil, env_db: nil, env_project: nil)
      selected.db_path.should eq(File.join(link, Gori::Project::DB_FILE))
      selected.project_slug.should eq("alpha")
      selected.project_name.should eq(project.name)
    end
  end

  it "still serves the active TUI project when --use-active-project is opted in" do
    with_isolated_gori_home do |base|
      Gori::Paths.ensure_dirs
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      active = registry.create("active engagement")
      store = Gori::Store.open(active.db_path)
      store.close
      Gori::Paths.write_active_project(active.db_path)
      plain_dir = File.join(base, "not-a-repository")
      Dir.mkdir_p(plain_dir)

      selected = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: plain_dir,
        use_active_project: true,
        env_db: nil, env_project: nil)
      selected.bound?.should be_true
      selected.db_path.should eq(active.db_path)
      selected.source.should eq("active-tui")
    end
  end

  it "retains a project's workspace when selecting its database or the active marker" do
    with_isolated_gori_home do |base|
      workspace = make_git_workspace(base, "engagement")
      Gori::Paths.ensure_dirs
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      project = registry.create_for_workspace("engagement", File.realpath(workspace))
      Gori::Store.open(project.db_path).close
      Gori::Paths.write_active_project(project.db_path)

      selections = [
        Gori::MCP::ProjectResolver.resolve(project.db_path, nil, env_db: nil, env_project: nil),
        Gori::MCP::ProjectResolver.resolve(nil, nil, env_db: project.db_path, env_project: nil),
        Gori::MCP::ProjectResolver.resolve(nil, nil, use_active_project: true, env_db: nil, env_project: nil),
      ]
      selections.map(&.source).should eq(["--db", "GORI_MCP_DB", "active-tui"])
      selections.each do |selection|
        selection.workspace_root.should eq(File.realpath(workspace))
        selection.project_id.should eq(registry.id_of(project))
      end
    end
  end

  it "resolves a quoted home-relative database path for both explicit and environment selectors" do
    with_isolated_gori_home do
      db = File.tempfile("gori-mcp-resolver-", ".db", dir: Path.home.to_s)
      db.close
      begin
        path = "~/#{File.basename(db.path)}"
        expected = File.expand_path(db.path)
        explicit = Gori::MCP::ProjectResolver.resolve(path, nil,
          workspace_project: false, env_db: nil, env_project: nil)
        explicit.db_path.should eq(expected)
        explicit.source.should eq("--db")
        env = Gori::MCP::ProjectResolver.resolve(nil, nil,
          workspace_project: false, env_db: path, env_project: nil)
        env.db_path.should eq(expected)
        env.source.should eq("GORI_MCP_DB")
      ensure
        db.delete
      end
    end
  end

  it "refuses a --db (or GORI_MCP_DB) file that does not exist instead of creating it (#1667)" do
    with_isolated_gori_home do |base|
      missing = File.join(base, "nope.db")
      expect_raises(Gori::MCP::ProjectResolver::Error, "--db database does not exist: #{missing}") do
        Gori::MCP::ProjectResolver.resolve(missing, nil, workspace_project: false, env_db: nil, env_project: nil)
      end
      expect_raises(Gori::MCP::ProjectResolver::Error, "GORI_MCP_DB database does not exist") do
        Gori::MCP::ProjectResolver.resolve(nil, nil, workspace_project: false, env_db: missing, env_project: nil)
      end
      Dir.children(base).should_not contain("nope.db")
    end
  end

  describe "--workspace" do
    it "binds a directory that is not a Git workspace, and reuses the binding on later launches" do
      with_isolated_gori_home do |base|
        folder = File.join(base, "workspaces", "acme-corp")
        Dir.mkdir_p(folder)

        first = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: folder,
          env_db: nil, env_project: nil)
        first.bound?.should be_true
        first.project_name.should eq("acme-corp")
        first.workspace_root.should eq(File.realpath(folder))
        first.source.should eq("workspace-created")
        first.auto_created.should be_true
        Gori::Store.open(first.db_path.not_nil!).close

        again = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: folder,
          env_db: nil, env_project: nil)
        again.db_path.should eq(first.db_path)
        again.project_id.should eq(first.project_id)
        again.source.should eq("workspace-binding")
        again.auto_created.should be_false
      end
    end

    it "keeps the binding across a rename, since it is keyed on the path and not the name" do
      with_isolated_gori_home do |base|
        folder = File.join(base, "engagement")
        Dir.mkdir_p(folder)
        first = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: folder,
          env_db: nil, env_project: nil)
        Gori::Store.open(first.db_path.not_nil!).close
        registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
        registry.rename(registry.find(first.project_slug.not_nil!).not_nil!, "ACME external")

        again = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: folder,
          env_db: nil, env_project: nil)
        again.db_path.should eq(first.db_path)
        again.project_name.should eq("ACME external")
      end
    end

    it "binds the named directory itself, not the Git workspace the process was started in" do
      with_isolated_gori_home do |base|
        repo = make_git_workspace(base, "target-repo")
        folder = File.join(base, "workspace-folder")
        Dir.mkdir_p(folder)

        selected = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: repo, workspace: folder,
          env_db: nil, env_project: nil)
        selected.workspace_root.should eq(File.realpath(folder))
        selected.project_name.should eq("workspace-folder")

        # …and a directory INSIDE a repository is its own root, not the repository's.
        nested = File.join(repo, "notes")
        Dir.mkdir_p(nested)
        inner = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: nested,
          env_db: nil, env_project: nil)
        inner.workspace_root.should eq(File.realpath(nested))
      end
    end

    it "shares the binding a Git launch made for the same directory, under any spelling" do
      with_isolated_gori_home do |base|
        repo = make_git_workspace(base, "repo")
        by_git = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: repo, env_db: nil, env_project: nil)
        Gori::Store.open(by_git.db_path.not_nil!).close

        spelled = File.join(repo, "..", "repo")
        by_flag = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: spelled,
          env_db: nil, env_project: nil)
        by_flag.db_path.should eq(by_git.db_path)
        by_flag.source.should eq("workspace-binding")
      end
    end

    it "keys the binding on the canonical path: two same-named folders stay apart, a symlink does not" do
      with_isolated_gori_home do |base|
        first_dir = File.join(base, "a", "acme")
        second_dir = File.join(base, "b", "acme")
        Dir.mkdir_p(first_dir)
        Dir.mkdir_p(second_dir)
        link = File.join(base, "acme-link")
        File.symlink(first_dir, link)

        first = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: first_dir,
          env_db: nil, env_project: nil)
        Gori::Store.open(first.db_path.not_nil!).close
        second = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: second_dir,
          env_db: nil, env_project: nil)
        second.db_path.should_not eq(first.db_path)
        second.project_slug.should eq("acme-2")
        second.workspace_root.should eq(File.realpath(second_dir))

        via_link = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: link,
          env_db: nil, env_project: nil)
        via_link.db_path.should eq(first.db_path)
        via_link.workspace_root.should eq(File.realpath(first_dir))
        via_link.source.should eq("workspace-binding")
      end
    end

    it "wins over GORI_MCP_DB / GORI_MCP_PROJECT, like every other command-line selector" do
      with_isolated_gori_home do |base|
        Gori::Paths.ensure_dirs
        registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
        other = registry.create("other")
        Gori::Store.open(other.db_path).close
        folder = File.join(base, "folder")
        Dir.mkdir_p(folder)

        selected = Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: folder,
          env_db: other.db_path, env_project: "other")
        selected.workspace_root.should eq(File.realpath(folder))
        selected.db_path.should_not eq(other.db_path)
      end
    end

    it "refuses a directory that does not exist instead of creating a project for it" do
      with_isolated_gori_home do |base|
        missing = File.join(base, "no-such-folder")
        expect_raises(Gori::MCP::ProjectResolver::Error, "--workspace directory does not exist: ") do
          Gori::MCP::ProjectResolver.resolve(nil, nil, cwd: base, workspace: missing,
            env_db: nil, env_project: nil)
        end
        Dir.exists?(missing).should be_false
        Dir.children(Gori::Paths.projects_dir).reject(&.starts_with?('.')).should be_empty
      end
    end
  end
end
