require "./bundle"

module Mcpb
  # `scripts/package_mcpb.cr`. Split out so a spec can call it without packing
  # a release, and so the script file itself stays the one-line entry point
  # `scripts/script_check.sh` compiles.
  module CLI
    USAGE = <<-TEXT
      usage: package_mcpb.cr --os linux|osx|windows --arch x86_64|arm64 \\
                             --input PATH --output PATH [--version SEMVER] [--icon PATH]
             package_mcpb.cr --check PATH

      Linux and Windows --input is the static release binary. macOS --input is the
      .tar.gz from scripts/package-macos.sh (gori plus lib/). The manifest version
      is shard.yml unless --version is set. --check reads a bundle back and refuses
      one that would not launch.
      TEXT

    def self.start(argv : Array(String)) : Nil
      run(argv)
    rescue ex : Error
      STDERR.puts ex.message
      exit 1
    end

    def self.run(argv : Array(String)) : Nil
      if argv.empty? || argv.includes?("--help") || argv.includes?("-h")
        raise Error.new(USAGE)
      end
      flags = parse(argv)
      if path = flags.check
        raise Error.new("--check reads one bundle and takes no other flags") if flags.packing?
        summary = Mcpb.validate!(read_output(path))
        puts "#{path}: gori #{summary.version} (#{summary.platform}, #{summary.entry})"
        return
      end
      write_bundle(flags)
    end

    record Flags, os : String?, arch : String?, input : String?, output : String?,
      version : String?, icon : String?, check : String? do
      def packing? : Bool
        !os.nil? || !arch.nil? || !input.nil? || !output.nil? || !version.nil? || !icon.nil?
      end
    end

    def self.parse(argv : Array(String)) : Flags
      os = arch = input = output = version = icon = check = nil
      index = 0
      while index < argv.size
        arg = argv[index]
        case arg
        when "--os"      then os = value(argv, index)
        when "--arch"    then arch = value(argv, index)
        when "--input"   then input = value(argv, index)
        when "--output"  then output = value(argv, index)
        when "--version" then version = value(argv, index)
        when "--icon"    then icon = value(argv, index)
        when "--check"   then check = value(argv, index)
        else                  raise Error.new("unknown argument #{arg}\n#{USAGE}")
        end
        index += 2
      end
      Flags.new(os, arch, input, output, version, icon, check)
    end

    def self.write_bundle(flags : Flags) : Nil
      os_text = flags.os || raise Error.new("missing --os")
      arch_text = flags.arch || raise Error.new("missing --arch")
      input = flags.input || raise Error.new("missing --input")
      output = flags.output || raise Error.new("missing --output")
      os = Os.parse(os_text)
      arch = Mcpb.normalize_arch(arch_text)
      version = flags.version || Mcpb.version_from_shard(SHARD)
      icon_path = flags.icon || ICON
      bytes = Mcpb.pack_input(os, version, input, read_output(icon_path))
      Mcpb.validate!(bytes)
      Dir.mkdir_p(File.dirname(output))
      File.write(output, bytes)
      puts "wrote #{output} (#{os.filename_token}/#{arch}, gori #{version})"
    end

    def self.value(argv : Array(String), index : Int32) : String
      argv[index + 1]? || raise Error.new("#{argv[index]} needs a value")
    end

    def self.read_output(path : String) : Bytes
      info = File.info(path, follow_symlinks: false)
      raise Error.new("#{path} is not a file") unless info.file?
      data = Bytes.new(info.size)
      File.open(path) do |file|
        file.read_fully(data)
      end
      data
    rescue ex : File::Error
      raise Error.new("#{path}: #{ex.message}")
    end

    SHARD = File.expand_path("../../shard.yml", __DIR__)
    ICON  = File.expand_path("../../packaging/mcpb/icon.png", __DIR__)
  end
end
