# A build-only frontend for Crystal 1.22.3 app and spec builds.
# Use the installed compiler sources without the docs and playground dependencies
# that compiler/requires would pull in through the command line interface.

# This single-threaded frontend processes one build per process. Keep
# immutable start/end pairs in chunks for that build. Cloning a typed
# method then copies just the index, and appending a span never moves
# earlier chunks. A source assignment only changes the receiving node.
module Crystal::SourceSpans
  alias Span = Tuple(Location?, Location?)
  CHUNK      = 4096
  MAX_CHUNKS = (1_u64 << 31) // CHUNK
  @@spans = [Array(Span).new(CHUNK) << {nil, nil}]

  def self.get(index : UInt32) : Span
    @@spans[index // CHUNK][index % CHUNK]
  end

  def self.add(first : Location?, last : Location?) : UInt32
    return 0_u32 unless first || last
    if @@spans.last.size == CHUNK
      raise "Too many source spans" if @@spans.size == MAX_CHUNKS
      @@spans << Array(Span).new(CHUNK)
    end
    index = (@@spans.size - 1) * CHUNK + @@spans.last.size
    @@spans.last << {first, last}
    index.to_u32
  end
end

abstract class Crystal::ASTNode
  # The top bit holds the inference flag. The remaining bits index a pair
  # of locations. Zero is the shared pair for nodes without source text.
  DIRTY = 1_u32 << 31
  @source : UInt32 = 0

  private def span
    SourceSpans.get(@source & ~DIRTY)
  end

  def location
    span[0]
  end

  def end_location
    span[1]
  end

  def location=(value : Location?)
    first, last = span
    @source = (@source & DIRTY) | SourceSpans.add(value, last) unless first.same?(value)
    value
  end

  def end_location=(value : Location?)
    first, last = span
    @source = (@source & DIRTY) | SourceSpans.add(first, value) unless last.same?(value)
    value
  end

  protected def source_index
    # Some nodes derive a missing location from a child. A clone needs
    # the resolved positions, just as in Crystal's original clone method.
    first, last = span
    start = location
    finish = end_location
    return @source & ~DIRTY if first.same?(start) && last.same?(finish)
    SourceSpans.add(start, finish)
  end
end

require "log"
require "compiler/crystal/annotatable"
require "compiler/crystal/program"
require "compiler/crystal/compiler"
require "compiler/crystal/config"
require "compiler/crystal/crystal_path"
require "compiler/crystal/error"
require "compiler/crystal/exception"
require "compiler/crystal/macros"
require "compiler/crystal/progress_tracker"
require "compiler/crystal/semantic"
require "compiler/crystal/types"
require "compiler/crystal/util"
require "compiler/crystal/warnings"
require "compiler/crystal/formatter"
require "compiler/crystal/tools/formatter"
require "compiler/crystal/syntax"
require "compiler/crystal/tools/dependencies"
require "compiler/crystal/semantic/*"
require "compiler/crystal/macros/*"
require "compiler/crystal/codegen/*"
require "./compact_nodes"

# These are the two Crystal::Command exits used by compiler.cr.
class Crystal::Command
  enum Exit
    FAILURE     = 1
    USAGE_ERROR = FAILURE
  end
end

lib LibLLVM
  fun dispose_module = LLVMDisposeModule(mod : ModuleRef)
  fun discard_value_names = LLVMContextSetDiscardValueNames(context : ContextRef, discard : Int)
end

lib LibGC
  fun collect_and_unmap = GC_gcollect_and_unmap
  fun set_free_space_divisor = GC_set_free_space_divisor(value : LibC::SizeT)
end

# This compiler only builds without debug info. Local SSA names would be
# discarded on the way to the object file anyway.
class LLVM::Context
  def self.new(*, dispose_on_finalize : Bool = true)
    context = previous_def
    LibLLVM.discard_value_names(context, 1)
    context
  end
end

# Once inference is complete, no more type changes are broadcast. Drop the
# reverse links during the existing final traversal. Keep dependencies and
# typed call targets, which the code generator still reads.
class Crystal::ASTNode
  def release_inference
    @observers = Observers.new
  end
end

# The compiler replaces a call's target list on each lookup. For a single
# match all callers of the same typed definition can share that array.
class Crystal::Def
  @single_target : Array(Def)?

  def single_target(matches)
    @single_target ||= matches
  end
end

class Crystal::Call
  def lookup_matches
    matches = previous_def
    matches && matches.size == 1 ? matches.first.single_target(matches) : matches
  end

  def release_inference
    super
    @parent_visitor = nil
  end
end

class Crystal::CleanupTransformer
  def after_transform(node)
    previous_def
    node.release_inference
  end
end

class Crystal::Program
  # A run macro such as ECR's template processor can trigger a second build
  # late in type inference. Populate Crystal's normal macro cache in a short-
  # lived process, then let Crystal validate and read its dependency manifest.
  def macro_compile(filename)
    if compiler.try(&.separate_backend?)
      executable = Process.executable_path || abort "Cannot locate the spec compiler"
      status = Process.run(executable, ["--macro", filename], output: :inherit, error: :inherit)
      abort "Could not compile macro #{filename}" unless status.success?
    end
    previous_def
  end

  def codegen(node, single_module = false, debug = Debug::Default, frame_pointers = FramePointers::Auto)
    # Only here does LLVM's IR start growing alongside the typed program.
    # Use the tighter GC budget for this phase of the outer build.
    if divisor = compiler.try(&.codegen_divisor)
      LibGC.set_free_space_divisor(divisor)
    end
    LibGC.collect_and_unmap
    previous_def
  end
end

class Crystal::CodeGenVisitor
  # Keep Crystal's main module and distribute type methods over three more.
  # IR generation is single-threaded. Modules can share the context and type
  # cache here because the parallel backend reads each in its own process.
  def type_module(type)
    return @main_module_info if @single_module || !type || type.is_a?(Program) || type.is_a?(LibType)
    @types_to_modules[type] ||= begin
      name = type.remove_typedef.instance_type.to_s
      group = name.each_byte.reduce(0_u32) { |hash, byte| (hash &* 31) &+ byte } % 3
      key = "spec-#{group}"
      @modules[key] ||= begin
        mod = configure_module(@main_llvm_context.new_module(key))
        ModuleInfo.new(mod, @main_llvm_typer, new_builder(@main_llvm_context))
      end
    end
  end
end

class Crystal::Compiler
  getter? separate_backend = false
  getter codegen_divisor : UInt64?

  private def codegen(program, units : Array(CompilationUnit), output_filename, output_dir)
    # Crystal also creates a compiler for macro runs. It must finish compiling
    # and linking the macro before the outer semantic pass can continue.
    return previous_def unless @separate_backend

    warnings.report(STDERR)
    LibGC.collect_and_unmap
    # The runner owns a private directory for the executable and objects.
    output = File.expand_path(output_filename)
    paths = units.map_with_index do |unit, i|
      path = "#{output}.#{i}#{unit.object_extension}"
      raise "Could not write #{path}.bc" unless unit.llvm_mod.write_bitcode_to_file(path + ".bc") == 0
      # No later stage reads this IR. Free it before the next bitcode
      # writer allocates its buffers. The context stays with the other modules.
      unit.llvm_mod.take_ownership { raise "LLVM module already owned" }
      LibLLVM.dispose_module(unit.llvm_mod)
      path
    end
    linker, command, args = linker_command(program, paths, output, output_dir, expand: true)
    {% if flag?(:msvc) %}
      # Windows cannot replace the running process and preserve its exit
      # status. Return the linker invocation to the waiting parent instead.
      File.write(@plan.not_nil!, {linker, command, paths}.to_json)
    {% else %}
      # Replacing the process gives the OS the entire compiler heap back before
      # any LLVM workers start. Preserve the compiler's own link flags and argv.
      executable = Process.executable_path || abort "Cannot locate the spec compiler"
      abort "Missing linker arguments" unless args
      Process.exec(executable, ["--emit", linker, command] + args)
    {% end %}
  end

  private def emit_objects(linker, command, paths)
    workers = paths.map do |path|
      Process.new("llc-19", ["-O0", "-filetype=obj", "-relocation-model=pic", "-global-isel=0",
                             path + ".bc", "-o", path], error: :inherit)
    end
    statuses = workers.map(&.wait)
    abort "Failed to generate objects" unless statuses.all?(&.success?)
    run_linker(linker, command, paths)
  end

  def build_target(args)
    case args.first
    when "--macro"
      return new_program([Source.new("spec", "")]).macro_compile(args[1])
    when "--emit"
      return emit_objects(args[1], args[2], args[3..])
    when "--codegen-gc"
      args.shift
      @codegen_divisor = args.shift.to_u64
      abort "Expected a positive GC divisor" if @codegen_divisor == 0
    end
    @separate_backend = true
    self.single_module = false
    self.debug = Crystal::Debug::None
    warnings.exclude_lib_path = true
    source = if filename = args[1]?
               Source.new(File.expand_path(filename), File.read(filename))
             else
               Source.new("spec", STDIN.gets_to_end)
             end
    compile(source, args.first)
  rescue ex : Crystal::CodeError
    ex.color = STDERR.tty?
    abort ex.to_s
  rescue ex : Crystal::CompilerError
    abort ex.message.to_s, ex.status
  end
end

{% if flag?(:msvc) %}
  require "./windows"
  Crystal::Compiler.new.build_windows(ARGV)
{% else %}
  Crystal::Compiler.new.build_target(ARGV)
{% end %}
