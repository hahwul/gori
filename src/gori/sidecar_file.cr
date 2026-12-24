module Gori
  # Opens a lock or marker file gori keeps beside a database (`x.db.open.lock`,
  # `x.db.capture.lock`, …). `--db` can name a database in a folder somebody else packed or can
  # write to, and these names are predictable: a link planted there would have gori create, lock
  # or read whatever it points at, and a FIFO would hang the open.
  #
  # Only the LAST path component is judged. A project reached through a linked directory
  # (`$GORI_HOME` kept in a dotfiles repo) is the operator's own arrangement and keeps working.
  module SidecarFile
    # Something other than a regular file has the name. A `File::Error`, like every other way the
    # open fails, so a caller that already handles an unwritable directory handles this too.
    class NotRegular < File::Error
      def initialize(path : String, type : File::Type)
        super("cannot use #{path}: not a regular file (#{type.to_s.downcase})", file: path)
      end
    end

    # What the operator has to do about `ex`, or nil when it is an ordinary open failure.
    def self.fix(ex : Exception) : String?
      "remove #{ex.file}" if ex.is_a?(NotRegular)
    end

    # `mode` is "r", or "a" to write and create a missing file. There is no "w": truncating
    # would race a peer's own open, and destroy a file hard-linked to the name.
    #
    # Returns the descriptor rather than a `File`, which Crystal cannot build from one.
    def self.open(path : String, mode : String,
                  perm : File::Permissions = File::DEFAULT_CREATE_PERMISSIONS) : IO::FileDescriptor
      flags = case mode
              when "r" then LibC::O_RDONLY
              when "a" then LibC::O_WRONLY | LibC::O_CREAT | LibC::O_APPEND
              else          raise ArgumentError.new("sidecar file: unsupported mode #{mode.inspect}")
              end
      {% if flag?(:win32) %}
        # No O_NOFOLLOW to ask for here, so the name is judged just before the open.
        refuse_special(path)
        File.open(path, mode, perm)
      {% else %}
        # Judged by the open itself, so nothing can be swapped in between a check and the open.
        # O_NONBLOCK is for a FIFO, and means nothing to a regular file.
        fd = LibC.open(path.check_no_null_byte,
          flags | LibC::O_NOFOLLOW | LibC::O_NONBLOCK | LibC::O_CLOEXEC, LibC::Int.new(perm.value))
        if fd == -1
          error = Errno.value
          refuse_special(path) # a link or a FIFO fails with an errno that does not say so
          raise File::Error.from_os_error("Error opening file with mode '#{mode}'", error, file: path)
        end
        file = IO::FileDescriptor.new(fd)
        type = file.info.type
        unless type.file?
          file.close
          raise NotRegular.new(path, type)
        end
        file
      {% end %}
    end

    private def self.refuse_special(path : String) : Nil
      info = File.info?(path, follow_symlinks: false) rescue nil
      raise NotRegular.new(path, info.type) if info && !info.file?
    end
  end
end
