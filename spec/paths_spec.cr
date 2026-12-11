require "./spec_helper"
require "file_utils"

{% if flag?(:win32) %}
  @[Link("kernel32")]
  lib WindowsPathSpecKernel
    fun GetShortPathNameW(long : UInt16*, short : UInt16*, length : UInt32) : UInt32
  end

  private def short_windows_path(path : String) : String?
    buffer = Slice(UInt16).new(32_768)
    length = WindowsPathSpecKernel.GetShortPathNameW(path.to_utf16, buffer, buffer.size)
    return nil if length.zero? || length >= buffer.size
    result = String.from_utf16(buffer[0, length])
    result if result.downcase != path.downcase
  end
{% end %}

private def mode_of(path : String) : Int32
  (File.info(path).permissions.value & 0o777).to_i
end

private def with_tmp_dir(&)
  dir = File.tempname("gori-paths")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

# `ensure_dir` locks gori's own tree to 0700 (captured traffic, the CA key, settings.json).
# The `tighten:` split exists because ONE caller — Settings.save under `gori --config PATH` —
# passes a directory the operator named rather than one gori owns, and re-moding that is a
# side effect nobody asked for.
describe Gori::Paths do
  describe ".ensure_dir" do
    it "creates a missing directory at 0700" do
      posix_only!("POSIX mode bits")
      with_tmp_dir do |dir|
        fresh = File.join(dir, "made", "by", "gori")
        Gori::Paths.ensure_dir(fresh)
        mode_of(fresh).should eq(0o700)
      end
    end

    # `Dir.exists?` raises on a symlink loop (and an unsearchable parent); that read as a
    # backtrace from every command instead of the one-line error an unusable home gets.
    it "refuses a symlink-loop path with a Gori::Error" do
      posix_only!("symlinks")
      with_tmp_dir do |dir|
        loop_path = File.join(dir, "loop")
        File.symlink(loop_path, loop_path)
        expect_raises(Gori::Error) { Gori::Paths.ensure_dir(File.join(loop_path, "x")) }
      end
    end

    it "tightens a pre-existing loose directory by default" do
      posix_only!("POSIX mode bits")
      with_tmp_dir do |dir|
        # An 0755 tree from an install that predates DIR_MODE.
        File.chmod(dir, 0o755)
        Gori::Paths.ensure_dir(dir)
        mode_of(dir).should eq(0o700)
      end
    end

    # The regression this pair pins: `--config ~/dotfiles/gori.json` used to chmod
    # ~/dotfiles to 0700, and a relative `--config gori.json` did it to the working
    # directory.
    it "leaves a pre-existing directory's mode alone with tighten: false" do
      posix_only!("POSIX mode bits")
      with_tmp_dir do |dir|
        File.chmod(dir, 0o755)
        Gori::Paths.ensure_dir(dir, tighten: false)
        mode_of(dir).should eq(0o755)
      end
    end

    # Not owning a directory it FINDS does not mean not owning one it MAKES: an intermediate
    # gori has to create for the config file is still gori's, so it is created locked.
    it "still creates a missing directory at 0700 with tighten: false" do
      posix_only!("POSIX mode bits")
      with_tmp_dir do |dir|
        File.chmod(dir, 0o755)
        nested = File.join(dir, "profiles")
        Gori::Paths.ensure_dir(nested, tighten: false)
        mode_of(nested).should eq(0o700)
        mode_of(dir).should eq(0o755) # the parent it merely passed through is untouched
      end
    end

    # mkdir_p answers "another instance won the race" and "a plain FILE is sitting here"
    # with the same File::AlreadyExistsError, and ensure_dir used to swallow both as the
    # benign one. `gori ca --ca-dir notes.txt` then failed at the first write, reporting
    # `BIO_new_file(notes.txt/root.crt.pem) failed` — neither the operator's argument nor
    # what was wrong with it.
    it "raises naming the path when a file occupies it" do
      with_tmp_dir do |dir|
        occupied = File.join(dir, "notes.txt")
        File.write(occupied, "not a directory")
        ex = expect_raises(Gori::Error, /not a directory/) do
          Gori::Paths.ensure_dir(occupied)
        end
        ex.message.not_nil!.should contain(occupied)
        File.read(occupied).should eq("not a directory") # refused, not clobbered
      end
    end

    # Same verdict on the tighten: false path — it is the one `--ca-dir` / `--config` take,
    # so it is the one an operator reaches this error through.
    it "raises on an occupied path with tighten: false too" do
      with_tmp_dir do |dir|
        occupied = File.join(dir, "gori.json")
        File.write(occupied, "{}")
        expect_raises(Gori::Error, /not a directory/) do
          Gori::Paths.ensure_dir(occupied, tighten: false)
        end
      end
    end
  end
end

# `Gori::Error` is the project's EXPECTED-error type, and `CLI.run` rescues exactly that to
# print one actionable line — anything else reaches the top of the process as a Crystal
# backtrace. `Paths.ensure_dirs` is the FIRST thing `gori tutorial` and `gori wizard` do, so a
# $GORI_HOME that cannot be created met the operator with eleven frames of Dir#mkdir_p before
# either command had drawn anything.
describe Gori::Paths do
  describe ".ensure_dir failure reporting" do
    it "reports an unwritable parent as a Gori::Error, not a File::Error" do
      posix_only!("a read-only directory (Windows has no directory write bit)")
      with_tmp_dir do |dir|
        locked = File.join(dir, "locked")
        Dir.mkdir(locked, 0o500) # readable + traversable, NOT writable
        begin
          ex = expect_raises(Gori::Error) do
            Gori::Paths.ensure_dir(File.join(locked, "gori"))
          end
          # …and it still names the path, which is the whole point of raising it here rather
          # than letting the first write downstream report it.
          ex.message.to_s.should contain("gori")
        ensure
          File.chmod(locked, 0o700) # so the tmp dir can be torn down
        end
      end
    end

    # The pre-existing conversion, unchanged by the one above: File::AlreadyExistsError covers
    # BOTH "another instance won the race" and "a plain FILE occupies this path", and only the
    # second is an error — so it must not be swallowed by the new File::Error arm.
    it "still reports a file in the directory's place" do
      with_tmp_dir do |dir|
        occupied = File.join(dir, "notes.txt")
        File.write(occupied, "")
        ex = expect_raises(Gori::Error) { Gori::Paths.ensure_dir(occupied) }
        ex.message.to_s.should contain("not a directory")
      end
    end

    # And the benign race still is one: a directory that already exists is a no-op, not a raise.
    it "does not raise when the directory is already there" do
      with_tmp_dir do |dir|
        Gori::Paths.ensure_dir(dir)
        Gori::Paths.ensure_dir(dir)
      end
    end
  end
end

describe Gori::Paths do
  # `File::SEPARATOR` is `/` everywhere, but a joined or resolved Windows path separates with `\`:
  # the archive's protected-destination check and map-local's confinement both ask this.
  describe ".within?" do
    it "takes either separator, and never a sibling that merely shares the prefix" do
      dir = File.join(Dir.tempdir, "gori-within")
      Gori::Paths.within?(dir, dir).should be_true
      Gori::Paths.within?(File.join(dir, "a", "b.db"), dir).should be_true
      Gori::Paths.within?("#{dir}/a", dir).should be_true
      Gori::Paths.within?(File.join(dir, "a"), "#{dir}/").should be_true
      Gori::Paths.within?("#{dir}-other", dir).should be_false
      Gori::Paths.within?(File.join("#{dir}-other", "a"), dir).should be_false
    end
  end

  # Windows' realpath keeps the caller's case and NTFS ignores it, so two spellings of one
  # database must still give one identity (registry `--db` match, archive guard, lock key).
  describe ".fold_case" do
    it "folds a Windows path so a differently cased spelling compares equal" do
      registry = %q(C:\Users\Me\.gori\projects\Acme\gori.db)
      typed = %q(c:\users\me\.gori\projects\acme\gori.db)
      Gori::Paths.fold_case(typed, windows: true).should eq(Gori::Paths.fold_case(registry, windows: true))
    end

    it "keeps a POSIX path as spelled" do
      Gori::Paths.fold_case("/Users/Me/x.db", windows: false).should eq("/Users/Me/x.db")
    end
  end

  describe ".device_name?" do
    it "knows Windows' device names, with any extension and in any case" do
      ["con", "PRN", "Aux", "nul.txt", "NUL.tar.gz", "com1", "LPT9.log", "com¹"].each do |n|
        Gori::Paths.device_name?(n, windows: true).should be_true
      end
      ["console", "auxiliary.txt", "com", "lpt10", "_aux", "my-nul", "con-2"].each do |n|
        Gori::Paths.device_name?(n, windows: true).should be_false
      end
    end

    it "reserves nothing off Windows" do
      Gori::Paths.device_name?("aux", windows: false).should be_false
    end
  end

  {% if flag?(:win32) %}
    describe ".canonical_file" do
      it "expands an existing Windows 8.3 alias" do
        with_tmp_dir do |dir|
          candidates = [dir, ENV["ProgramFiles"]?, ENV["ProgramFiles(x86)"]?].compact
          pair = candidates.compact_map { |path| short_windows_path(path).try { |short| {path, short} } }.first?
          pending!("no DOS short names are available on the test volumes") unless pair
          long, short = pair.not_nil!
          Gori::Paths.real_file(short).should eq(Gori::Paths.real_file(long))
          Gori::Paths.canonical_file(short).should eq(Gori::Paths.canonical_file(long))
        end
      end

      it "preserves an explicit Windows filesystem prefix when opening the resolved path" do
        with_tmp_dir do |dir|
          path = File.join(dir, "prefixed.db")
          File.write(path, "db")
          prefix = "\\\\?\\"
          prefixed = prefix + File.expand_path(path)

          Gori::Paths.canonical_file(prefixed).should eq(Gori::Paths.canonical_file(path))
          resolved = Gori::Paths.real_file(prefixed)
          resolved.starts_with?(prefix).should be_true
          File.read(resolved).should eq("db")
        end
      end

      it "keeps spellings distinct in a case-sensitive Windows directory" do
        with_tmp_dir do |dir|
          enabled = Process.run("fsutil.exe", ["file", "setCaseSensitiveInfo", dir, "enable"],
            output: :close, error: :close).success?
          pending!("case-sensitive directories are unavailable on the test volume") unless enabled
          lower = File.join(dir, "gori.db")
          upper = File.join(dir, "GORI.DB")
          Gori::Paths.case_sensitive_directory?(dir).should be_true
          Gori::Paths.canonical_file(lower).should_not eq(Gori::Paths.canonical_file(upper))
          File.write(lower, "lower")
          File.write(upper, "upper")
          Gori::Paths.canonical_file(lower).should_not eq(Gori::Paths.canonical_file(upper))
          Gori::Project.new("p", upper).canonical?.should be_false
        end
      end

      it "gives a file reached by a differently cased path the same identity" do
        dir = File.join(Dir.tempdir, "gori-Case-#{Random::Secure.hex(4)}")
        Dir.mkdir_p(dir)
        begin
          db = File.join(dir, "Gori-Ärger.db")
          File.write(db, "")
          Gori::Paths.canonical_file(db.upcase).should eq(Gori::Paths.canonical_file(db))
          Gori::Paths.canonical_file(File.join(dir.downcase, "new.db"))
            .should eq(Gori::Paths.canonical_file(File.join(dir, "NEW.db")))
        ensure
          FileUtils.rm_rf(dir)
        end
      end
    end
  {% end %}
end
