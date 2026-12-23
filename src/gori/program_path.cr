module Gori
  # Where a program named without a directory is: PATH, and never the current directory.
  #
  # On Windows both `Process.find_executable` and `CreateProcessW` look in the current directory
  # before PATH, so a file in the folder gori was started from, often a cloned repository, could
  # stand in for `adb`, `codex` or a rule's own `jq`. A name with a directory in it is taken as
  # written on every platform.
  module ProgramPath
    def self.find(name : String, path : String? = ENV["PATH"]?) : String?
      {% if flag?(:win32) %}
        return on_path(name, path) if bare?(name)
      {% end %}
      Process.find_executable(name, path)
    end

    # What to give `Process.new` for `name`. Raises what the spawn itself raises for a program that
    # is not there when only the current directory has one.
    #
    # Any other name Crystal does not find is left to Windows, which looks in places a PATH walk
    # misses: a Microsoft Store alias (`python`, `pwsh`) is a link Crystal cannot open, and the
    # system folders need not be on PATH.
    def self.to_run(name : String, path : String? = ENV["PATH"]?) : String
      {% if flag?(:win32) %}
        if bare?(name)
          found = on_path(name, path)
          return found if found
          if in_current_dir?(name)
            raise File::NotFoundError.new("'#{name}' is only in the current folder, which gori does not run a " \
                                          "program from: write .\\#{name} if you mean that one", file: name)
          end
        end
      {% end %}
      name
    end

    # As `CreateProcessW` would find it there: by its name, or with `.exe` added.
    def self.in_current_dir?(name : String) : Bool
      File.exists?(name) || File.exists?("#{name}.exe")
    rescue File::Error # a name Windows cannot spell as a file
      false
    end

    def self.bare?(name : String) : Bool
      !name.each_char.any?(&.in?('/', '\\', ':'))
    end

    # Asked one directory at a time: given a name with a directory in it, `find_executable`
    # looks there alone, and still adds `.exe`.
    def self.on_path(name : String, path : String?) : String?
      return nil if name.empty?
      path.try &.split(Process::PATH_DELIMITER) do |dir|
        next if dir.empty?
        found = Process.find_executable(File.join(dir, name), nil)
        return found if found
      end
      nil
    end
  end
end
