require "json"
require "./bind_address"
require "./capture_lock"
require "./durable_file"
require "./paths"
require "./sidecar_file"

module Gori
  # Per-project capture sidecar written by the session that holds the capture lock.
  # The project picker reads it (together with a flock probe) to show the live bind
  # address of a project opened in another gori instance. The file alone is NOT
  # authoritative — only a held `.capture.lock` means the project is live.
  class CaptureStatus
    STATUS_FILE = ".capture.status"

    # `ca_cert_path` is the root CA the capturing session signs with — absent from a marker an
    # older gori wrote. It is here because the CA is chosen per PROCESS (`gori --ca-dir DIR`),
    # so another process pointing a client at this capture (`gori run shell`) cannot derive it
    # from the project: the default CA dir would name a CA this session never presents.
    # `applied_generation`: the scope generation (`Store::SCOPE_GENERATION_KEY`) this capture
    # has loaded and is enforcing; nil from a capture older than the field.
    record Status, host : String, port : Int32, listening : Bool, ca_cert_path : String? = nil,
      applied_generation : Int64? = nil

    # The legacy per-DIRECTORY marker path (`<dir>/.capture.status`), which the canonical
    # registry db keeps — see Project#capture_status_path for why anything else does not.
    #
    # `path` takes a DIRECTORY because the project picker legitimately has only that:
    # it lists registry projects, whose marker is at the legacy path by definition. The WRITERS
    # are `_at`-only on purpose — a directory-keyed write is the defect this file's history is
    # about (two `--db` databases in one directory sharing one marker), so there is no
    # directory-keyed writer left for a new caller to reach for.
    def self.path(dir : String) : String
      File.join(dir, STATUS_FILE)
    end

    # Write the marker at an explicit PATH. The path-taking pair (`write_at`/`read_at`)
    # exists for the same reason `CaptureLock.try_at` does: this marker is the
    # companion of a capture lock, and the lock is keyed on the DB FILE, so the marker has to
    # be too or the pair disagrees about which capture it describes. Two `--db` databases in
    # one directory each hold their OWN lock — deliberately, they are separate databases with
    # separate capture sessions — and both used to write this ONE directory-keyed file: the
    # second one's bind address overwrote the first's, and the first to close DELETED the
    # marker of a session still capturing. The picker then showed a live project on the wrong
    # port, or live with no address at all.
    def self.write_at(marker : String, host : String, port : Int32, listening : Bool,
                      ca_cert_path : String? = nil, applied_generation : Int64? = nil) : Nil
      # `Paths.ensure_dir`, not a bare `Dir.mkdir_p`: this can be the call that creates a
      # project directory, and every gori dir is owner-only 0700 (see Paths::DIR_MODE) —
      # the captured traffic DB lands in here. A plain mkdir_p leaves it at the umask,
      # world-traversable on a shared host.
      #
      # `tighten: false` because this directory is not always gori's. `Project#dir` is
      # `File.dirname(db_path)`, so a `--db /shared/team/traffic.db` project borrows an
      # arbitrary parent (project.cr says so); chmod'ing THAT to 0700 would strip group
      # access from a directory gori merely found. A dir gori creates still lands at 0700.
      Paths.ensure_dir(File.dirname(marker), tighten: false)
      payload = JSON.build do |j|
        j.object do
          j.field "host", host
          j.field "port", port
          j.field "listening", listening
          # Absolute: the reader is another process, with its own working directory.
          j.field "ca", File.expand_path(ca_cert_path) if ca_cert_path
          j.field "applied_generation", applied_generation if applied_generation
        end
      end
      # 0644 is the fallback for a file that does not exist yet; this marker holds a bind
      # address, not a secret, and the 0700 dir above is what keeps it private. `follow: false`
      # because a borrowed `--db` directory can carry a link under this name, and nobody links a
      # marker on purpose: the write replaces the link, never the file it points at.
      DurableFile.write(marker, payload, perm: File::Permissions.new(0o644), follow: false)
    end

    # This process's uid as `File::Info#owner_id` spells it, nil on Windows, which has none.
    def self.uid : String?
      {% if flag?(:win32) %}
        nil
      {% else %}
        LibC.getuid.to_s
      {% end %}
    end

    # The first of a capture's lock and marker that another user owns, nil when neither is. A
    # `--db` database can sit in a folder others write to, and the marker names both the proxy a
    # client is pointed at and the CA it is told to trust: only this user's own gori may.
    def self.foreign_file(lock_path : String, marker : String, uid : String? = self.uid) : String?
      return nil unless uid
      {lock_path, marker}.find do |path|
        info = File.info?(path, follow_symlinks: false) rescue nil
        info && info.owner_id != uid
      end
    end

    # The status of a capture another instance is running RIGHT NOW, nil when there is none
    # to report. This is the header's rule as one call: the marker is believed only while its
    # lock is held, so the marker a SIGKILLed capture left behind reads as no capture at all.
    #
    # The marker is looked for first because the probe ACQUIRES the lock to answer, and a
    # capture that starts in that instant finds its own lock taken. A project nobody is
    # capturing has no marker (the holder deletes it on close), so it is never probed. A
    # killed capture's marker is probed, so a caller that polls must stop asking about a
    # marker it has found dead until the marker changes (`Session#peer_capture_status`).
    #
    # Do not ask this about a lock the calling instance holds itself: the probe cannot tell
    # that holder from another one.
    #
    # Another user's capture is no capture either (`foreign_file`).
    def self.live_at(lock_path : String, marker : String, uid : String? = self.uid) : Status?
      return nil unless File.exists?(marker)
      return nil if foreign_file(lock_path, marker, uid)
      return nil unless CaptureLock.held_at?(lock_path)
      read_at(marker, uid)
    rescue
      # Informational, like the write side: a lock that cannot be probed is no capture to
      # report, and this is asked from a render path.
      nil
    end

    # Parse a status file; nil on missing, corrupt, or partial writes, and on one `owner` (a uid)
    # does not own. That is judged on the open file: the name can be swapped after `foreign_file`.
    def self.read_at(p : String, owner : String? = nil) : Status?
      return nil unless File.exists?(p)
      file = SidecarFile.open(p, "r")
      json = begin
        return nil if owner && file.info.owner_id != owner
        JSON.parse(file)
      ensure
        file.close
      end
      Status.new(
        host: json["host"].as_s,
        port: json["port"].as_i,
        listening: json["listening"].as_bool,
        ca_cert_path: json["ca"]?.try(&.as_s?).try(&.presence),
        applied_generation: json["applied_generation"]?.try(&.as_i64?),
      )
    rescue
      nil
    end
  end
end
