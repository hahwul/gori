# Use the LLVM shipped with Crystal. Keep this process small so the
# frontend exits before any of the object writers start.
class Crystal::Compiler
  @plan : String?

  def build_windows(args)
    self.static = true
    executable = Process.executable_path || abort "Cannot locate the spec compiler"
    case args.first
    when "--macro"
      build_target(args)
    when "--frontend"
      @plan = args[1]
      build_target(args[2..])
    when "--object"
      buffer = LLVM::MemoryBuffer.from_file(args[1] + ".bc")
      mod = LLVM::Module.parse(buffer, LLVM::Context.new)
      create_target_machine.emit_obj_to_file(mod, args[1])
    else
      plan = File.tempfile("gori-build", ".json")
      plan.close
      begin
        status = Process.run(executable, ["--frontend", plan.path] + args, output: :inherit, error: :inherit)
        raise CompilerError.new("Windows frontend failed", status: status.exit_code) unless status.success?
        linker, command, paths = Tuple(String, String, Array(String)).from_json(File.read(plan.path))
        workers = paths.map do |path|
          Process.new(executable, ["--object", path], error: :inherit)
        end
        raise CompilerError.new("Failed to generate objects") unless workers.map(&.wait).all?(&.success?)
        run_linker(linker, command, nil)
      ensure
        plan.delete
      end
    end
  rescue ex : Crystal::CompilerError
    abort ex.message.to_s, ex.status
  end
end
