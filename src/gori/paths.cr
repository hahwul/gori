require "./durable_file"

module Gori
  # gori keeps everything under ONE directory — `~/.gori` by default, overridable
  # with `$GORI_HOME`: settings.json, the CA (machine secret + the cert the user
  # installs), per-project workspaces + their DBs, and the log. A single tree is
  # easier to find / back up / wipe than the XDG config/data split for a data-heavy
  # workspace tool (and is consistent cross-platform).
  module Paths
    def self.home_dir : String
      ENV["GORI_HOME"]?.presence || File.join(home, ".gori")
    end

    # `Path.home` RAISES when HOME is unset and the uid has no passwd entry (`env -i` in a bare
    # container), which reached the operator as a backtrace from the first settings read.
    private def self.home : String
      Path.home.to_s
    rescue ex : RuntimeError
      raise Gori::Error.new("cannot find a home directory (#{ex.message}); set GORI_HOME")
    end

    def self.default_db : String
      File.join(home_dir, "gori.db")
    end

    # Root for per-project workspaces (each project = a subdir with its own DB).
    def self.projects_dir : String
      File.join(home_dir, "projects")
    end

    # User colour themes: each `*.json` here is loaded as a selectable TUI theme
    # (filename stem = theme name), merged after the built-ins. See Tui::Theme.load_custom.
    def self.themes_dir : String
      File.join(home_dir, "themes")
    end

    def self.wallpapers_dir : String
      File.join(home_dir, "wallpapers")
    end

    # What `gori mcp` records about its own use when `mcp.usage_log` is on (`MCP::UsageLog`):
    # one global file rather than one beside each project database, so no archive, delete or
    # prune path has to learn about it, and so it never has to name a project.
    def self.mcp_usage_log : String
      File.join(home_dir, "mcp-usage.jsonl")
    end

    # The key behind every `[REDACTED:<tag>]` (`Settings.arm_redaction`). A file of its own, so a
    # plain read that needs it never writes settings.json.
    def self.redaction_key_file : String
      File.join(home_dir, "redaction.key")
    end

    def self.default_ca_dir : String
      File.join(home_dir, "ca")
    end

    # Where `gori run shell` writes the CA bundles it points a terminal's tools at: the system
    # roots plus gori's, content-addressed (see ShellEnv.bundle). Public certificates only.
    def self.shell_dir : String
      File.join(home_dir, "shell")
    end

    # Convention dir for fuzzer wordlists: bare (slash-less) names typed into the
    # Fuzzer's wordlist field auto-complete from here (and the current dir). Users
    # drop `*.txt` lists in here for discovery without typing a full path.
    def self.wordlists_dir : String
      File.join(home_dir, "wordlists")
    end

    # Convention dir for gRPC `.proto` schemas: FileDescriptorSet files (`protoc
    # --descriptor_set_out`). A project whose "Proto schema" setting is blank loads every
    # descriptor set found here, and a bare (slash-less) name typed into that field resolves
    # against it first — the same rule `wordlists_dir` gives the Fuzzer's payload field.
    def self.protos_dir : String
      File.join(home_dir, "protos")
    end

    # A tiny global marker holding the DB PATH of the project the interactive TUI last
    # opened. Headless MCP uses this only after an explicit opt-in (`--use-active-project`);
    # otherwise MCP outside a Git workspace starts unbound so the agent can list/create/
    # switch. A source workspace must never silently inherit another repository's active
    # project. Path (not name) avoids display-name/slug ambiguity.
    def self.active_project_file : String
      File.join(home_dir, "active_project")
    end

    def self.write_active_project(path : String) : Nil
      ensure_dir(home_dir)
      # Via DurableFile for its temp cleanup as much as its durability: the old staging here
      # swallowed every failure at the method-level rescue and left `active_project.tmp.<pid>`
      # behind, and nothing in the tree ever swept those.
      DurableFile.write(active_project_file, path, perm: File::Permissions.new(0o644))
    rescue
      # best-effort: a missing/failed marker leaves explicit active-project lookup unavailable.
    end

    def self.read_active_project : String?
      File.read(active_project_file).strip.presence
    rescue
      nil
    end

    # Identity key for an existing path, or for a leaf whose parent is known. On Windows
    # the filesystem supplies long names and spelling for existing entries. An uncreated
    # leaf follows its directory's case rules.
    def self.canonical_file(path : String) : String
      {% if flag?(:win32) %}
        if File.exists?(path)
          return windows_final_path(path) || fold_case(File.realpath(path))
        end

        name = File.basename(path)
        canonical = with_windows_path(File.dirname(path)) do |handle|
          if parent = windows_final_path(handle)
            leaf = windows_case_sensitive?(handle) ? name : fold_case(name)
            File.join(parent, leaf)
          end
        end
        return canonical if canonical
      {% end %}
      fold_case(real_file(path))
    rescue
      fold_case(path)
    end

    # The path to use for filesystem operations, including creating adjacent sidecars.
    # Resolve an existing parent when the leaf has yet to be created.
    def self.real_file(path : String) : String
      if File.exists?(path)
        {% if flag?(:win32) %}
          return windows_final_path(path, preserve_prefix: windows_verbatim?(path)) || File.realpath(path)
        {% else %}
          return File.realpath(path)
        {% end %}
      end

      dir = File.dirname(path)
      parent = {% if flag?(:win32) %}
                 windows_final_path(dir, preserve_prefix: windows_verbatim?(dir)) || File.realpath(dir)
               {% else %}
                 File.realpath(dir)
               {% end %}
      File.join(parent, File.basename(path))
    rescue
      path
    end

    # Unicode case folding for unresolved Windows names. Existing identities come from the
    # filesystem, which also distinguishes entries in a case-sensitive directory.
    def self.fold_case(path : String, windows : Bool = {{ flag?(:win32) }}) : String
      windows && path.valid_encoding? ? path.downcase : path
    end

    def self.case_sensitive_directory?(path : String) : Bool
      {% if flag?(:win32) %}
        with_windows_path(path) { |handle| windows_case_sensitive?(handle) } || false
      {% else %}
        true
      {% end %}
    end

    {% if flag?(:win32) %}
      @[Link("kernel32")]
      lib Kernel32
        fun GetFinalPathNameByHandleW(file : LibC::HANDLE, buffer : UInt16*, length : UInt32, flags : UInt32) : UInt32
      end

      # FileCaseSensitiveInfo from FILE_INFO_BY_HANDLE_CLASS.
      private FILE_CASE_SENSITIVE_INFO    = LibC::FILE_INFO_BY_HANDLE_CLASS.new(23)
      private FILE_CS_FLAG_CASE_SENSITIVE = 1_u32

      private def self.with_windows_path(path : String, &)
        return unless File.exists?(path)
        handle = LibC.CreateFileW(path.to_utf16, LibC::FILE_READ_ATTRIBUTES,
          LibC::DEFAULT_SHARE_MODE, nil, LibC::OPEN_EXISTING, LibC::FILE_FLAG_BACKUP_SEMANTICS, nil)
        return if handle == LibC::INVALID_HANDLE_VALUE

        begin
          yield handle
        ensure
          LibC.CloseHandle(handle)
        end
      end

      private def self.windows_final_path(path : String, *, preserve_prefix : Bool = false) : String?
        with_windows_path(path) { |handle| windows_final_path(handle, preserve_prefix: preserve_prefix) }
      end

      private def self.windows_final_path(handle : LibC::HANDLE, *, preserve_prefix : Bool = false) : String?
        size = 512
        loop do
          buffer = Slice(UInt16).new(size)
          # The zero flags select a normalized DOS path, including expanded short names.
          count = Kernel32.GetFinalPathNameByHandleW(handle, buffer, size, 0)
          return nil if count.zero? || count > 32_768
          if count < size
            resolved = String.from_utf16(buffer[0, count])
            return preserve_prefix ? resolved : unprefix_windows_path(resolved)
          end
          size = count.to_i + 1
        end
      end

      private def self.windows_case_sensitive?(handle : LibC::HANDLE) : Bool
        flags = 0_u32
        LibC.GetFileInformationByHandleEx(handle, FILE_CASE_SENSITIVE_INFO, pointerof(flags), sizeof(UInt32)) != 0 &&
          flags.bits_set?(FILE_CS_FLAG_CASE_SENSITIVE)
      end

      private def self.windows_verbatim?(path : String) : Bool
        path.starts_with?("\\\\?\\")
      end

      private def self.unprefix_windows_path(path : String) : String
        if path.starts_with?("\\\\?\\UNC\\")
          "\\\\" + path[8..]
        elsif path.starts_with?("\\\\?\\") && path[5]? == ':'
          path[4..]
        else
          path
        end
      end
    {% end %}

    # Win32 reserves these device names for a file or directory, with any extension too (`nul.txt`
    # is `NUL`): "Naming Files, Paths, and Namespaces". Never reserved elsewhere, so a name gori
    # already made on macOS or Linux keeps its meaning.
    WINDOWS_DEVICE_NAME = /\A(?:con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(?:\.|\z)/i

    def self.device_name?(name : String, windows : Bool = {{ flag?(:win32) }}) : Bool
      windows && name.valid_encoding? && WINDOWS_DEVICE_NAME.matches?(name)
    end

    # Whether *path* is *dir* itself or anything beneath it. Both sides are compared as given,
    # so canonicalize them first (`canonical_file`) when they may be spelled differently.
    # Either separator counts: `File::SEPARATOR` is `/` on every platform, while Windows joins
    # and resolves paths with `\`.
    def self.within?(path : String, dir : String) : Bool
      return true if path == dir
      base = dir.rstrip(Path::SEPARATORS.join)
      path.starts_with?(base) && Path::SEPARATORS.includes?(path[base.size]?)
    end

    def self.ensure_dirs : Nil
      ensure_dir(home_dir)
      ensure_dir(projects_dir) # lock the projects ROOT too (registry only mkdir's leaves)
      ensure_dir(wordlists_dir)
      # …and the `.proto` convention dir beside it (#823), for the same reason: the Project
      # pane's blank-field placeholder, the CHANGELOG and the config reference all tell an
      # operator to drop a descriptor set in here, and a directory that does not exist yet is
      # a worse answer than an empty one.
      ensure_dir(protos_dir)
    end

    # gori's tree holds captured traffic (per-project DBs), the CA private key, and
    # settings.json — secrets other local users on a shared host must not read. So
    # every gori dir is owner-only 0700, NOT left at the umask default (a fresh
    # `~/.gori` was 0755 = world-traversable, exposing world-readable project DBs
    # underneath). 0700 has no group/other bits for any umask to strip, so
    # `mkdir_p(mode)` yields it exactly; the explicit chmod additionally tightens a
    # pre-existing 0755 dir from an older install. Mirrors cert_authority.cr locking
    # the CA key to 0600 rather than trusting umask.
    DIR_MODE = 0o700

    # Race-tolerant `mkdir -p` at 0700 (see DIR_MODE): two gori instances can start
    # simultaneously and both create a fresh dir — one wins the mkdir, the other must
    # not crash.
    #
    # `tighten: false` keeps the 0700 creation but skips the chmod on a directory that was
    # ALREADY there. The distinction is ownership, not mode: a directory gori makes is gori's
    # to lock down, one it merely FINDS belongs to whoever made it. Every caller but one names
    # a path inside GORI_HOME, where the two are the same thing — but `gori --config PATH`
    # takes an arbitrary path, and its parent can be a shared checkout, a dotfiles repo, or
    # (for a relative `--config`) the working directory. Silently stripping group/other off
    # those is a side effect nobody asked for, and it is not what protects the file anyway:
    # the settings file itself is written 0600 (see Settings.write_private).
    def self.ensure_dir(path : String, *, tighten : Bool = true) : Nil
      # Sampled BEFORE the mkdir: only a dir we create is ours to mode. `Dir.exists?` RAISES on
      # an unsearchable parent or a symlink loop; mkdir_p then raises the same, as a Gori::Error.
      ours = !(Dir.exists?(path) rescue true)
      begin
        Dir.mkdir_p(path, DIR_MODE)
      rescue File::AlreadyExistsError
        # created concurrently by another instance — it exists now, at DIR_MODE already
        ours = false
      rescue ex : File::Error
        # Every OTHER way mkdir can fail is one the operator can act on: a $GORI_HOME that is
        # unwritable or on a read-only mount, a full disk, a stale NFS handle. Gori::Error is
        # this project's EXPECTED-error type, and `CLI.run` rescues exactly that to print one
        # actionable line; anything else reaches the top of the process as a Crystal
        # backtrace. `Paths.ensure_dirs` is the FIRST thing `gori tutorial` and `gori wizard`
        # do, so a read-only home met an operator with eleven frames of Dir#mkdir_p before
        # either command had drawn anything.
        #
        # Same reasoning as the `path exists and is not a directory` raise below, and the same
        # place to apply it — while the path is still in hand, rather than however far
        # downstream the first write happens to be. Every ensure_dirs caller inherits it: the
        # eight in cli.cr, App#initialize, and Settings.save (whose blanket rescue already
        # swallows this, unchanged).
        raise Gori::Error.new(ex.message.presence || "cannot create directory: #{path}")
      end
      # mkdir_p raises AlreadyExists for BOTH "another instance won the race" and "a plain
      # FILE occupies this path", and only the first is benign. Say which, here, while the
      # path is still in hand: left to the caller it surfaces however far downstream the
      # first write happens to be — `gori ca --ca-dir notes.txt` reported
      # `BIO_new_file(notes.txt/root.crt.pem) failed`, which names neither the argument the
      # operator typed nor what is wrong with it.
      raise Gori::Error.new("path exists and is not a directory: #{path}") unless (Dir.exists?(path) rescue false)
      # 0700 has no group/other bits for any umask to strip, so a dir we created is already
      # exact; the chmod is for a pre-0700 dir from an older install.
      File.chmod(path, DIR_MODE) rescue nil if ours || tighten
    end
  end
end
