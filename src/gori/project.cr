require "digest/sha256"
require "file_utils"
require "./capture_lock"
require "./capture_status"
require "./paths"

module Gori
  # A workspace: a named SQLite DB, so each project's history/sitemap/etc. are
  # isolated (P5). A "temp" project is ephemeral and its directory is removed
  # when the session closes.
  struct Project
    DB_FILE = "gori.db"

    # The settings key holding the operator-written description — what the project is FOR,
    # typed on the Project tab or handed to `create`/`create_project` at birth. One home,
    # beside the DB filename, because it already had two spellings (the registry's write and
    # the Project tab's read) and each surface that learns to report it would otherwise add
    # another: a reader keyed on a typo is an empty description, which reads as a project
    # that was never described.
    DESCRIPTION_KEY = "description"

    # What `ProjectArchive` leaves beside a description an archive brought: its digest. Not a flag,
    # so any later write of the description, by any surface or an older gori, makes it this
    # operator's own with nothing to clear.
    IMPORTED_DESCRIPTION_KEY = "description_imported"

    def self.description_mark(description : String) : String
      Digest::SHA256.hexdigest(description)
    end

    # Whether `description` is still the text an archive brought, given the stored `mark`.
    def self.imported_description?(description : String?, mark : String?) : Bool
      return false unless description && mark
      description_mark(description) == mark
    end

    getter name : String
    getter db_path : String
    getter? ephemeral : Bool

    # The database path is immutable. Registry entries and picker rows use
    # this same parent for every sidecar, sort key and display lookup.
    getter dir : String

    def initialize(@name : String, @db_path : String, @ephemeral : Bool = false)
      @dir = File.dirname(@db_path)
    end

    # Path of this project's advisory capture lock — keyed on the DB FILE, not the parent
    # directory, so two independent `--db` databases that happen to share a directory don't
    # falsely serialize (each is its own database with its own capture session). The canonical
    # registry db (DB_FILE) keeps the legacy per-directory lock path (`<dir>/.capture.lock`),
    # so the registry's directory-based CaptureLock.held? guards (delete/rename) still detect a
    # live capturer with no regression.
    def capture_lock_path : String
      sidecar_path(CaptureLock.path(dir), ".capture.lock")
    end

    # Path of this project's capture-status marker, keyed exactly like the lock above and for
    # the same reason: the marker DESCRIBES the capture the lock guards, so if the two are
    # keyed differently they describe different things. They were — the lock on the db file,
    # the marker on the parent directory — so two `--db` databases sharing a directory, which
    # correctly hold independent locks and capture at the same time, shared ONE marker: the
    # second session's bind address overwrote the first's, and whichever closed first deleted
    # the marker belonging to a session still live. The picker reads that marker to say where
    # a project opened in another window is listening, so it reported the wrong port, or a
    # live project with no address.
    #
    # The canonical registry db keeps the legacy per-directory path, so the picker's read of
    # `CaptureStatus.path(project.dir)` (and every existing marker on disk) is unchanged.
    def capture_status_path : String
      sidecar_path(CaptureStatus.path(dir), ".capture.status")
    end

    # The keying rule the two sidecars above share, expressed once: the canonical registry db
    # keeps its LEGACY per-directory path (so every marker already on disk, and every dir-based
    # probe, keeps working), and anything else — a `--db` file — is keyed on the DATABASE. Their
    # own comments insist the two must agree, which is an invariant a second copy of the ternary
    # can only weaken: a third sidecar, or a change to what counts as canonical, would have to be
    # applied everywhere for it to hold.
    private def sidecar_path(legacy : String, suffix : String) : String
      canonical? ? legacy : "#{@db_path}#{suffix}"
    end

    # Whether this database carries the CANONICAL registry filename (`gori.db`), as opposed to
    # an arbitrary `--db PATH` file that merely borrows a parent directory.
    #
    # NOT the same question as "is this a registry project": a `--db` aimed at some other
    # project's own `gori.db` (a backup, a copy under another root) answers true here while its
    # directory is not one the registry owns. Anything reading the registry's `.id` /
    # `.workspace` sidecars must ALSO check the parent against `Paths.projects_dir` — see
    # `ProjectView#registry_project?`, which is exactly that pairing.
    #
    # Extracted from `sidecar_path` rather than copied at the new call site, because the rule
    # above insists the two sidecars agree about it. One predicate, so a change to what counts
    # as canonical lands everywhere at once.
    def canonical? : Bool
      name = File.basename(@db_path)
      return true if name == DB_FILE
      Paths.fold_case(name) == DB_FILE && !Paths.case_sensitive_directory?(dir)
    end

    # A one-line, operator-readable reason this project's store would not open, for a
    # surface that has nowhere to put a backtrace (the TUI picker). The exception alone is
    # useless there: SQLite answers "the parent directory does not exist", "this file is not
    # a database" and "no read permission" with the same DB::ConnectionRefused. So name the
    # case from the PATH, which is what the operator can actually act on, and fall back to
    # the raw message only for what the path cannot explain. Wording mirrors what
    # `gori run --db` aborts with, so both surfaces describe one failure one way.
    def open_failure_reason(ex : Exception) : String
      parent = File.dirname(@db_path)
      # A message that already names this db is a complete sentence — `Store.open` raises one
      # for the case it diagnoses itself ("cannot open <path>: not a valid SQLite database"),
      # and re-deriving a guess from the path below would replace a true reason with a weaker
      # one while printing the path twice. Anything that does NOT name the path still gets
      # wrapped, so the project name the picker needs is not lost (a bare "disk is full").
      if (msg = ex.message.presence) && msg.includes?(@db_path)
        return msg
      end
      # Total: this runs inside a rescue, so a parent it cannot stat (ELOOP, EACCES) must fall
      # through to the generic line rather than raise out of it.
      return "cannot open #{@db_path}: no such directory: #{parent}" unless (Dir.exists?(parent) rescue true)
      if (File.exists?(@db_path) rescue false) && (ex.is_a?(DB::Error) || ex.is_a?(SQLite3::Exception))
        return "cannot open #{@db_path}: not a valid SQLite database (or unreadable)"
      end
      "could not open '#{@name}': #{ex.message.presence || ex.class}"
    end

    # Best-effort last-activity time, for the picker.
    #
    # The NEWER of the db file's mtime and the write-ahead log's, not the db file's alone.
    # gori runs SQLite in WAL mode, so a live session's writes land in `<db>-wal` and the
    # main file's mtime does not move until a CHECKPOINT — which happens when the last
    # connection closes. Reading only the db file therefore reports "last active" as the
    # moment the project was CREATED for the entire time it is open: the Project tab drew
    # `Activity` older than `Created`, and every peer reading a live project (MCP
    # `list_projects`, `gori run project list`, a second TUI's picker) saw the same stale
    # value. `Store.project_census` already guards the OPPOSITE direction (a read-only
    # census's close checkpoints and would stamp a project "just active", so it puts the
    # mtime back); this is the direction that was never covered.
    #
    # `File.info?` + rescue, not `File.exists?` then `File.info`: that pair is a TOCTOU
    # window a PEER closes routinely — `ProjectRegistry#delete` and MCP `delete_project`
    # `rm_rf` the workspace, so the file can vanish between the two calls and `File.info`
    # raises `File::NotFoundError` out of `ProjectRegistry#list`'s `sort_by!`, the picker's
    # row render and MCP `list_projects`. `File.info?` closes the vanish case; the rescue
    # covers the one it does not (an unreadable parent raises `File::AccessDeniedError`).
    # Both probes take that stance, and a missing WAL (checkpointed and cleaned up, or a
    # journal_mode that never made one) is simply nil rather than an error.
    # `disk_size` below already takes exactly this stance per entry.
    def last_modified : Time?
      listing_stats[:last_modified]
    end

    # One stat per file for the size and latest activity. CLI and MCP report
    # the main file alone. The picker includes pending writes in its size.
    def listing_stats(*, include_wal : Bool = false) : NamedTuple(db_size: Int64, last_modified: Time?)
      db = file_info?(@db_path)
      size = db.try(&.size) || 0_i64
      modified = db.try(&.modification_time)
      if wal = file_info?("#{@db_path}-wal")
        size += wal.size if include_wal
        stamp = wal.modification_time
        modified = stamp if !modified || stamp > modified
      end
      {db_size: size, last_modified: modified}
    end

    private def file_info?(path : String) : File::Info?
      File.info?(path)
    rescue File::Error
      nil
    end

    # On-disk size of the SQLite DB FILE — the main file only, deliberately: it is reported
    # as `db_size` by MCP `list_projects`/`project_info` and by `gori run project`, where it
    # means "the database", and widening it would move an agent-facing number. What an
    # operator wants to read as "how much room is this project taking" is `disk_size` below,
    # which counts the WAL and the sidecars; the Project tab's overview row uses that one.
    def db_size : Int64
      file_info?(@db_path).try(&.size) || 0_i64
    end

    # The database as it stands right now: the main file PLUS its write-ahead log.
    #
    # `db_size` alone answers "how big is the db file", which in WAL mode is not the same
    # question as "how much data does this project hold": until a checkpoint runs, every
    # captured flow lives in `<db>-wal` and the main file stays at whatever size it was
    # created. The Project tab's DB Size row read 4.0 KB for a project holding 3.1 MB of
    # capture. `-shm` is deliberately NOT counted — it is a shared-memory index, not data,
    # and it would put a fixed 32 KiB on top of every empty project.
    #
    # Unlike `disk_size` this is safe for a `--db PATH` project: it names two files rather
    # than walking a directory gori does not own.
    def db_size_with_wal : Int64
      db_size + (File.info?("#{@db_path}-wal").try(&.size) || 0_i64)
    rescue File::Error
      db_size
    end

    # Total bytes of every file under the project directory (DB + WAL/SHM + the dotfile
    # sidecars), for the "this is what you are deleting" previews. Walks with Dir.children
    # rather than Dir.glob: a glob pattern is built from the projects ROOT, so a home
    # directory holding `[`, `*` or `?` would silently match nothing and report 0 bytes for
    # a multi-GB capture — the one number an operator reads before confirming an
    # irreversible delete. Best-effort otherwise: anything that vanishes or is unreadable
    # mid-walk is skipped rather than raising.
    #
    # Meaningful only for a REGISTRY project, whose `dir` is its own workspace. A Project
    # built from an explicit `--db PATH` borrows an arbitrary parent directory, and walking
    # that is neither cheap nor meaningful.
    def disk_size : Int64
      d = dir
      return 0_i64 unless Dir.exists?(d)
      total = 0_i64
      pending = [d]
      while current = pending.pop?
        children = begin
          Dir.children(current)
        rescue
          next # a directory that vanished or became unlistable mid-walk
        end
        children.each do |child|
          path = File.join(current, child)
          info = File.info(path, follow_symlinks: false)
          if info.directory?
            pending << path
          else
            total += info.size
          end
        rescue
          # skip anything that vanished / is unreadable mid-walk
        end
      end
      total
    end

    # The registry's id sidecar. Defined here, and aliased as `ProjectRegistry::ID_FILE`, because
    # this file is loaded without the registry and the two must not drift apart.
    CREATED_MARKER = ".id"

    # Best-effort project creation time. The registry writes the `.id` sidecar once, when it
    # makes the project, so that file's mtime stays put. The directory's own mtime does not:
    # it moves whenever an entry is added or removed inside it (the open lock, the WAL), so a
    # project with no flows read "Created: <the last time it was opened>". A legacy or temp
    # project has no sidecar and keeps the directory's mtime, the old best effort. The EARLIER
    # of the two, because a legacy project's sidecar is backfilled long after it was made.
    def created : Time?
      marker = File.info?(File.join(dir, CREATED_MARKER)).try(&.modification_time)
      folder = File.info?(dir).try { |i| i.directory? ? i.modification_time : nil }
      marker && folder ? {marker, folder}.min : (marker || folder)
    rescue File::Error
      nil # same best-effort stance as `last_modified` — a peer may be deleting this project
    end

    # Remove the workspace from disk (temp projects only).
    def cleanup : Nil
      FileUtils.rm_rf(dir) if @ephemeral && Dir.exists?(dir)
    end
  end
end
