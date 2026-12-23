require "./program_path"

{% if flag?(:win32) %}
  module Gori::WindowsBatch
    @[Link("kernel32")]
    lib Kernel32
      fun GetSystemDirectoryW(buffer : UInt16*, size : UInt32) : UInt32
    end

    BATCH_EXTENSIONS = {".cmd", ".bat"}
    CMD_LINE_LIMIT   = 8191

    def self.run(program : String, args : Array(String), *, env : Process::Env = nil,
                 output : Process::Stdio = :inherit) : Process::Status
      if batch_extension?(program)
        script = ProgramPath.find(program, search_path(env))
        raise File::NotFoundError.new("Batch file not found", file: program) unless script
        return run_script(script, args, env, output)
      end

      begin
        Process.run(ProgramPath.to_run(program, search_path(env)), args, env: env, input: :inherit, output: output, error: :inherit)
      rescue ex : File::NotFoundError
        raise ex if Path[program].basename.includes?('.')
        path = search_path(env)
        script = BATCH_EXTENSIONS.compact_map { |ext| ProgramPath.find(program + ext, path) }.first?
        raise ex unless script
        run_script(script, args, env, output)
      end
    end

    private def self.batch_extension?(program : String) : Bool
      BATCH_EXTENSIONS.includes?(File.extname(program.rstrip(". ")).downcase)
    end

    private def self.search_path(env : Process::Env) : String?
      # Windows environment keys are case-insensitive.
      if entry = env.try(&.find { |key, _value| key.downcase == "path" })
        entry[1]
      else
        ENV["PATH"]?
      end
    end

    private def self.run_script(script : String, args : Array(String), env : Process::Env, output : Process::Stdio) : Process::Status
      values = [File.expand_path(script)] + args
      # CMD's double quotes protect spaces and command separators. Percent expansion
      # still runs inside quotes, and a launcher may turn delayed expansion back on.
      # Reject characters that would prevent a literal handoff to the batch file.
      if values.any? { |value| value.each_char.any? { |c| c.control? || c.in?('"', '%', '!') } }
        raise IO::Error.new("Windows batch paths and arguments cannot contain double quotes, % or !, or control characters")
      end

      line = String.build do |io|
        io << Process.quote_windows(system_cmd) << " /d /s /v:off /c \""
        values.join(io, ' ') { |value| io << '"' << value << '"' }
        io << '"'
      end
      if line.to_utf16.size > CMD_LINE_LIMIT
        raise IO::Error.new("Windows batch command line exceeds #{CMD_LINE_LIMIT} characters")
      end

      # On Windows Crystal accepts the full CreateProcessW command line with
      # shell: true and no argv. CMD receives its own quoting, avoiding CRT quoting.
      Process.run(line, shell: true, env: env, input: :inherit, output: output, error: :inherit)
    end

    private def self.system_cmd : String
      buffer = Slice(UInt16).new(32_768)
      length = Kernel32.GetSystemDirectoryW(buffer, buffer.size)
      if length.zero? || length >= buffer.size
        raise IO::Error.new("Cannot locate the Windows system directory")
      end
      File.join(String.from_utf16(buffer[0, length]), "cmd.exe")
    end
  end
{% end %}
