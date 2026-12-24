require "compress/deflate"
require "compress/zip"
require "digest/crc32"
require "file_utils"
require "json"

# Builds a Claude Desktop MCP Bundle (`.mcpb`): a zip whose `manifest.json` tells
# the app to launch the gori binary packed beside it.
#
# One bundle per OS and CPU. A single zip cannot pick an architecture, and the
# macOS binary only runs next to the `lib/` directory `scripts/package-macos.sh`
# rewrites into it, so the macOS input is that tarball rather than the raw
# executable. Linux and Windows inputs are the static release binaries.
#
# The installed server is `gori mcp --no-project --tools=@recon`. Claude's
# working directory is not an engagement, and `--no-project` keeps a cwd that
# happens to sit inside a Git checkout from becoming the project. `@recon` is
# the same profile `--install-*` writes, small enough to load into the client's
# context. Pinning a project stays on `gori mcp --install-claude`.
module Mcpb
  class Error < Exception
  end

  MANIFEST_VERSION = "0.3"
  SCHEMA           = "https://raw.githubusercontent.com/modelcontextprotocol/mcpb/main/schemas/mcpb-manifest-v0.3.schema.json"
  LAUNCH_ARGS      = ["mcp", "--no-project", "--tools=@recon"]
  # Fixed so two packs of the same bytes are the same file. 2026-01-01 00:00:00.
  DOS_DATE = ((2026 - 1980) << 9 | (1 << 5) | 1).to_u16
  DOS_TIME = 0_u16
  # Unix file modes, including the file type, stored in the zip's external attributes.
  MODE_FILE  = 0o100644_u32
  MODE_EXEC  = 0o100755_u32
  MAX_MEMBER = 256 * 1024 * 1024
  SEMVER     = /\A\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?\z/

  record Entry, name : String, data : Bytes, mode : UInt32
  record Summary, version : String, platform : String, entry : String

  enum Os
    Linux
    Osx
    Windows

    def self.parse(text : String) : Os
      case text
      when "linux"                  then Linux
      when "osx", "darwin", "macos" then Osx
      when "windows", "win32"       then Windows
      else
        raise Error.new("unsupported os #{text} (need linux, osx or windows)")
      end
    end

    def filename_token : String
      case self
      in .linux?   then "linux"
      in .osx?     then "osx"
      in .windows? then "windows"
      end
    end

    # Node's `process.platform`, which is what the manifest's `platforms` array uses.
    def mcpb_platform : String
      case self
      in .linux?   then "linux"
      in .osx?     then "darwin"
      in .windows? then "win32"
      end
    end

    def binary_name : String
      windows? ? "gori.exe" : "gori"
    end
  end

  def self.normalize_arch(arch : String) : String
    case arch
    when "x86_64", "amd64", "x64" then "x86_64"
    when "arm64", "aarch64"       then "arm64"
    else
      raise Error.new("unsupported arch #{arch} (need x86_64 or arm64)")
    end
  end

  def self.asset_name(version : String, os : Os, arch : String) : String
    check_version(version)
    "gori-v#{version}-#{os.filename_token}-#{normalize_arch(arch)}.mcpb"
  end

  def self.alias_asset_name(os : Os, arch : String) : String
    "gori-#{os.filename_token}-#{normalize_arch(arch)}.mcpb"
  end

  def self.version_from_shard(path : String) : String
    text = File.read(path)
    unless match = text.match(/^version:\s*(\S+)\s*$/m)
      raise Error.new("#{path} has no version")
    end
    version = match[1]
    check_version(version)
    version
  end

  def self.check_version(version : String) : Nil
    return if version.matches?(SEMVER)
    raise Error.new("version #{version.inspect} is not semver (shard.yml's version, with no v prefix)")
  end

  # *payload* is the server files (the binary, and on macOS `lib/`). The manifest
  # and icon are added here.
  def self.pack(os : Os, version : String, payload : Array(Entry), icon : Bytes) : Bytes
    check_version(version)
    raise Error.new("icon is not a PNG") unless png?(icon)
    check_payload!(os, payload)
    manifest = manifest_json(os, version).to_slice
    zip_entries([
      Entry.new("manifest.json", manifest, MODE_FILE),
      Entry.new("icon.png", icon, MODE_FILE),
    ] + payload)
  end

  def self.pack_input(os : Os, version : String, input : String, icon : Bytes) : Bytes
    pack(os, version, read_input(os, input), icon)
  end

  def self.read_input(os : Os, path : String) : Array(Entry)
    case os
    in .linux?, .windows?
      read_binary(os, path)
    in .osx?
      read_macos_archive(path)
    end
  end

  def self.validate!(bytes : Bytes) : Summary
    files = read_zip(bytes)
    manifest = files["manifest.json"]? || raise Error.new("mcpb is missing manifest.json")
    icon = files["icon.png"]? || raise Error.new("mcpb is missing icon.png")
    raise Error.new("icon.png is not a PNG") unless png?(icon.data)
    parsed = parse_manifest(manifest.data)
    summary = summary_of(parsed)
    os = os_for_platform(summary.platform)
    entry = files[summary.entry]? || raise Error.new("mcpb is missing #{summary.entry}")
    raise Error.new("#{summary.entry} is not executable in the zip") unless executable?(entry.mode)
    raise Error.new("#{summary.entry} is empty") if entry.data.empty?
    expect_payload(os, files.keys)
    summary
  end

  def self.manifest_json(os : Os, version : String) : String
    check_version(version)
    entry = os.binary_name
    JSON.build(indent: 2) do |json|
      json.object do
        json.field "$schema", SCHEMA
        json.field "manifest_version", MANIFEST_VERSION
        json.field "name", "gori"
        json.field "display_name", "gori"
        json.field "version", version
        json.field "description", "Local intercepting proxy for authorized security testing, over MCP."
        json.field "long_description", LONG_DESCRIPTION
        json.field "author" do
          json.object do
            json.field "name", "hahwul"
            json.field "email", "hahwul@gmail.com"
            json.field "url", "https://github.com/hahwul"
          end
        end
        json.field "repository" do
          json.object do
            json.field "type", "git"
            json.field "url", "https://github.com/hahwul/gori.git"
          end
        end
        json.field "homepage", "https://gori.hahwul.com/"
        json.field "documentation", "https://gori.hahwul.com/guide/mcp/"
        json.field "support", "https://github.com/hahwul/gori/issues"
        json.field "icon", "icon.png"
        json.field "keywords", %w[security proxy http intercept mcp]
        json.field "license", "Apache-2.0"
        json.field "compatibility" do
          json.object do
            json.field "claude_desktop", ">=0.10.0"
            json.field "platforms", [os.mcpb_platform]
          end
        end
        json.field "server" do
          json.object do
            json.field "type", "binary"
            json.field "entry_point", entry
            json.field "mcp_config" do
              json.object do
                json.field "command", "${__dirname}/#{entry}"
                json.field "args", LAUNCH_ARGS
              end
            end
          end
        end
        json.field "tools" do
          json.array do
            TOOLS.each do |name, description|
              json.object do
                json.field "name", name
                json.field "description", description
              end
            end
          end
        end
        json.field "tools_generated", true
      end
    end + "\n"
  end

  # Archive member names from `tar -tzf`, before anything is extracted.
  # Returns `{archive name, bundle path}` for the members to unpack.
  def self.select_macos_members(names : Array(String)) : Array({String, String})
    chosen = [] of {String, String}
    seen = Set(String).new
    names.each do |raw|
      text = raw.strip
      next if text.empty?
      bundle = normalize_member(text)
      next if bundle.nil?
      unless macos_bundle_name?(bundle)
        raise Error.new("macOS archive has an unexpected member #{text}")
      end
      raise Error.new("macOS archive repeats #{bundle}") if seen.includes?(bundle)
      seen.add(bundle)
      chosen << {text, bundle}
    end
    unless seen.includes?("gori")
      raise Error.new("macOS archive is missing gori (expected the tarball from scripts/package-macos.sh)")
    end
    unless seen.any?(&.starts_with?("lib/"))
      raise Error.new("macOS archive is missing lib/ (the dylibs package-macos.sh places beside gori)")
    end
    chosen
  end

  def self.png?(data : Bytes) : Bool
    data.size >= 8 && data[0, 8] == PNG_MAGIC
  end

  def self.executable?(mode : UInt32) : Bool
    (mode & 0o170000) == 0o100000 && (mode & 0o111) != 0
  end

  private LONG_DESCRIPTION = <<-TEXT
    gori is a local intercepting proxy for authorized security testing. This extension runs its MCP server on your machine, so Claude can read captured HTTP traffic and drive the same tools the workbench does: list or create a project, read flows, replay a request, and record issues. The server starts unbound, on the @recon tool profile. Ask Claude to list or create a project before looking at traffic. The bundle is the gori binary for one platform; it does not install the terminal UI.
    TEXT

  private TOOLS = [
    {"list_projects", "List gori projects"},
    {"create_project", "Create a project and bind it when none is open"},
    {"switch_project", "Bind an existing project"},
    {"list_history", "List captured HTTP flows"},
    {"send_request", "Send a request through gori"},
  ]

  private PNG_MAGIC = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, read_only: true]

  private def self.read_binary(os : Os, path : String) : Array(Entry)
    data = read_member_bytes(path, File.basename(path))
    case os
    in .linux?
      raise Error.new("#{path} is not an ELF binary") unless elf?(data)
    in .windows?
      raise Error.new("#{path} is not a Windows executable") unless mz?(data)
    in .osx?
      raise Error.new("internal: macOS bundles are packed from the tarball")
    end
    [Entry.new(os.binary_name, data, MODE_EXEC)]
  end

  private def self.elf?(data : Bytes) : Bool
    data.size >= 4 && data[0] == 0x7F && data[1] == 'E'.ord.to_u8 &&
      data[2] == 'L'.ord.to_u8 && data[3] == 'F'.ord.to_u8
  end

  private def self.mz?(data : Bytes) : Bool
    data.size >= 2 && data[0] == 'M'.ord.to_u8 && data[1] == 'Z'.ord.to_u8
  end

  private def self.read_macos_archive(path : String) : Array(Entry)
    raise Error.new("#{path} not found") unless File.file?(path)
    unless gzip_file?(path)
      raise Error.new("#{path} is not a gzip tarball (the macOS input is the archive from scripts/package-macos.sh)")
    end
    members = select_macos_members(capture("tar", ["-tzf", path]).split('\n'))
    dest = File.tempname("gori-mcpb")
    Dir.mkdir(dest, 0o700)
    begin
      run!("tar", ["-xzf", path, "-C", dest, "--"] + members.map(&.[0]))
      members.map { |_original, bundle| read_member(dest, bundle) }
    ensure
      FileUtils.rm_rf(dest)
    end
  end

  private def self.read_member(dest : String, bundle : String) : Entry
    path = File.join(dest, bundle)
    data = read_member_bytes(path, bundle)
    mode = bundle == "gori" ? MODE_EXEC : MODE_FILE
    Entry.new(bundle, data, mode)
  end

  private def self.read_member_bytes(path : String, label : String) : Bytes
    info = File.info(path, follow_symlinks: false)
    raise Error.new("#{label} is a symlink") if info.symlink?
    raise Error.new("#{label} is not a file") unless info.file?
    raise Error.new("#{label} is empty") if info.size == 0
    if info.size > MAX_MEMBER
      raise Error.new("#{label} is larger than #{MAX_MEMBER} bytes")
    end
    data = Bytes.new(info.size)
    File.open(path) do |file|
      file.read_fully(data)
    end
    data
  rescue ex : File::Error
    raise Error.new("#{label}: #{ex.message}")
  end

  private def self.gzip_file?(path : String) : Bool
    File.open(path) do |file|
      sig = Bytes.new(2)
      return false if file.read(sig) < 2
      sig == Bytes[0x1f, 0x8b]
    end
  rescue File::Error
    false
  end

  # `nil` for a directory entry. Raises when the name leaves the archive root.
  private def self.normalize_member(raw : String) : String?
    name = raw.gsub('\\', '/')
    while name.starts_with?("./")
      name = name[2..]
    end
    return nil if name.empty? || name == "." || name.ends_with?('/')
    if name.starts_with?('/') || name.split('/').includes?("..")
      raise Error.new("macOS archive member escapes the bundle: #{raw}")
    end
    name
  end

  # `gori`, or one file directly under `lib/`. A leading dot is a hidden file,
  # and a second slash would leave the directory package-macos.sh writes.
  private def self.macos_bundle_name?(name : String) : Bool
    name == "gori" || name.matches?(/\Alib\/[A-Za-z0-9][A-Za-z0-9._+-]*\z/)
  end

  private def self.capture(command : String, args : Array(String)) : String
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    status = Process.run(command, args, output: stdout, error: stderr)
    unless status.success?
      detail = stderr.to_s.strip
      detail = "exit #{status.exit_code}" if detail.empty?
      raise Error.new("#{command} failed: #{detail}")
    end
    stdout.to_s
  end

  private def self.run!(command : String, args : Array(String)) : Nil
    capture(command, args)
  end

  private def self.zip_entries(entries : Array(Entry)) : Bytes
    local = IO::Memory.new
    central = IO::Memory.new
    entries.sort_by(&.name).each do |entry|
      offset = local.bytesize.to_u32
      compressed = deflate(entry.data)
      crc = Digest::CRC32.checksum(entry.data)
      name = entry.name.to_slice
      usize = entry.data.size.to_u32
      write_local(local, name, crc, compressed, usize)
      write_central(central, name, crc, compressed, usize, entry.mode, offset)
    end
    archive = IO::Memory.new
    archive.write(local.to_slice)
    cd_offset = archive.bytesize.to_u32
    archive.write(central.to_slice)
    write_eocd(archive, entries.size.to_u16, central.bytesize.to_u32, cd_offset)
    archive.to_slice
  end

  private def self.deflate(data : Bytes) : Bytes
    io = IO::Memory.new
    Compress::Deflate::Writer.open(io) do |writer|
      writer.write(data)
    end
    io.to_slice
  end

  private def self.write_local(io : IO, name : Bytes, crc : UInt32, compressed : Bytes, usize : UInt32) : Nil
    write32(io, 0x04034b50_u32)
    write16(io, 20_u16)
    write16(io, 0_u16)
    write16(io, 8_u16)
    write16(io, DOS_TIME)
    write16(io, DOS_DATE)
    write32(io, crc)
    write32(io, compressed.size.to_u32)
    write32(io, usize)
    write16(io, name.size.to_u16)
    write16(io, 0_u16)
    io.write(name)
    io.write(compressed)
  end

  private def self.write_central(io : IO, name : Bytes, crc : UInt32, compressed : Bytes,
                                 usize : UInt32, mode : UInt32, offset : UInt32) : Nil
    write32(io, 0x02014b50_u32)
    write16(io, 0x0314_u16)
    write16(io, 20_u16)
    write16(io, 0_u16)
    write16(io, 8_u16)
    write16(io, DOS_TIME)
    write16(io, DOS_DATE)
    write32(io, crc)
    write32(io, compressed.size.to_u32)
    write32(io, usize)
    write16(io, name.size.to_u16)
    write16(io, 0_u16)
    write16(io, 0_u16)
    write16(io, 0_u16)
    write16(io, 0_u16)
    write32(io, mode << 16)
    write32(io, offset)
    io.write(name)
  end

  private def self.write_eocd(io : IO, count : UInt16, cd_size : UInt32, cd_offset : UInt32) : Nil
    write32(io, 0x06054b50_u32)
    write16(io, 0_u16)
    write16(io, 0_u16)
    write16(io, count)
    write16(io, count)
    write32(io, cd_size)
    write32(io, cd_offset)
    write16(io, 0_u16)
  end

  private def self.write16(io : IO, value : UInt16) : Nil
    io.write_bytes(value, IO::ByteFormat::LittleEndian)
  end

  private def self.write32(io : IO, value : UInt32) : Nil
    io.write_bytes(value, IO::ByteFormat::LittleEndian)
  end

  private def self.read_zip(bytes : Bytes) : Hash(String, Entry)
    modes = central_modes(bytes)
    files = {} of String => Entry
    Compress::Zip::Reader.open(IO::Memory.new(bytes)) do |zip|
      zip.each_entry do |entry|
        name = entry.filename
        data = entry.io.getb_to_end
        mode = modes[name]? || raise Error.new("zip entry #{name} has no central-directory mode")
        raise Error.new("zip repeats #{name}") if files.has_key?(name)
        files[name] = Entry.new(name, data, mode)
      end
    end
    missing = modes.keys - files.keys
    raise Error.new("zip central directory names #{missing.join(", ")} which are not stored") unless missing.empty?
    files
  end

  private def self.central_modes(bytes : Bytes) : Hash(String, UInt32)
    eocd = eocd_offset(bytes)
    count = u16(bytes, eocd + 10)
    offset = u32(bytes, eocd + 16).to_i
    modes = {} of String => UInt32
    count.times do
      raise Error.new("zip central directory is truncated") if offset + 46 > bytes.size
      raise Error.new("zip central directory is corrupt") unless u32(bytes, offset) == 0x02014b50
      name_len = u16(bytes, offset + 28).to_i
      extra_len = u16(bytes, offset + 30).to_i
      comment_len = u16(bytes, offset + 32).to_i
      mode = u32(bytes, offset + 38) >> 16
      start = offset + 46
      finish = start + name_len
      raise Error.new("zip central directory is truncated") if finish > bytes.size
      name = String.new(bytes[start, name_len])
      modes[name] = mode
      offset = finish + extra_len + comment_len
    end
    modes
  end

  private def self.eocd_offset(bytes : Bytes) : Int32
    min = {0, bytes.size - 22 - 65535}.max
    index = bytes.size - 22
    while index >= min
      return index if u32(bytes, index) == 0x06054b50
      index -= 1
    end
    raise Error.new("not a zip archive")
  end

  private def self.u16(bytes : Bytes, index : Int) : UInt16
    bytes[index].to_u16 | (bytes[index + 1].to_u16 << 8)
  end

  private def self.u32(bytes : Bytes, index : Int) : UInt32
    bytes[index].to_u32 | (bytes[index + 1].to_u32 << 8) |
      (bytes[index + 2].to_u32 << 16) | (bytes[index + 3].to_u32 << 24)
  end

  private def self.parse_manifest(data : Bytes) : JSON::Any
    JSON.parse(String.new(data))
  rescue ex : JSON::ParseException
    raise Error.new("manifest.json is not JSON: #{ex.message}")
  end

  private def self.summary_of(json : JSON::Any) : Summary
    obj = json.as_h? || raise Error.new("manifest.json is not an object")
    expect(obj, "manifest_version", MANIFEST_VERSION)
    expect(obj, "name", "gori")
    version = string_field(obj, "version")
    check_version(version)
    server = object_field(obj, "server")
    expect(server, "type", "binary")
    entry = string_field(server, "entry_point")
    config = object_field(server, "mcp_config")
    expect(config, "command", "${__dirname}/#{entry}")
    args = string_array(config, "args")
    raise Error.new("mcp_config.args must be #{LAUNCH_ARGS}") unless args == LAUNCH_ARGS
    generated = obj["tools_generated"]?.try(&.as_bool?)
    raise Error.new("tools_generated must be true") unless generated
    platforms = string_array(object_field(obj, "compatibility"), "platforms")
    raise Error.new("compatibility.platforms must name one platform") unless platforms.size == 1
    platform = platforms[0]
    expect_entry_for(platform, entry)
    Summary.new(version, platform, entry)
  end

  private def self.expect_entry_for(platform : String, entry : String) : Nil
    expected = os_for_platform(platform).binary_name
    raise Error.new("entry_point #{entry} does not match platform #{platform}") unless entry == expected
  end

  private def self.os_for_platform(platform : String) : Os
    case platform
    when "linux"  then Os::Linux
    when "darwin" then Os::Osx
    when "win32"  then Os::Windows
    else               raise Error.new("unsupported platform #{platform}")
    end
  end

  private def self.check_payload!(os : Os, payload : Array(Entry)) : Nil
    names = payload.map(&.name)
    raise Error.new("bundle has no server binary") if names.empty?
    raise Error.new("bundle repeats a path") unless names.uniq.size == names.size
    entry = os.binary_name
    raise Error.new("bundle is missing #{entry}") unless names.includes?(entry)
    %w[manifest.json icon.png].each do |reserved|
      raise Error.new("payload must not include #{reserved}") if names.includes?(reserved)
    end
    payload.each do |item|
      raise Error.new("bundle has an unexpected path #{item.name}") unless payload_path?(os, item.name)
    end
    if os.osx? && !names.any?(&.starts_with?("lib/"))
      raise Error.new("macOS bundle is missing lib/")
    end
  end

  private def self.payload_path?(os : Os, name : String) : Bool
    os.osx? ? macos_bundle_name?(name) : name == os.binary_name
  end

  private def self.expect_payload(os : Os, names : Array(String)) : Nil
    extra = names.reject { |name| name == "manifest.json" || name == "icon.png" || payload_path?(os, name) }
    raise Error.new("mcpb contains unexpected #{extra.join(", ")}") unless extra.empty?
    if os.osx? && !names.any?(&.starts_with?("lib/"))
      raise Error.new("macOS mcpb is missing lib/")
    end
  end

  private def self.expect(obj : Hash(String, JSON::Any), key : String, want : String) : Nil
    got = obj[key]?.try(&.as_s?)
    raise Error.new("manifest #{key} must be #{want.inspect}") unless got == want
  end

  private def self.string_field(obj : Hash(String, JSON::Any), key : String) : String
    obj[key]?.try(&.as_s?) || raise Error.new("manifest is missing #{key}")
  end

  private def self.object_field(obj : Hash(String, JSON::Any), key : String) : Hash(String, JSON::Any)
    obj[key]?.try(&.as_h?) || raise Error.new("manifest is missing #{key}")
  end

  private def self.array_field(obj : Hash(String, JSON::Any), key : String) : Array(JSON::Any)
    obj[key]?.try(&.as_a?) || raise Error.new("manifest is missing #{key}")
  end

  private def self.string_array(obj : Hash(String, JSON::Any), key : String) : Array(String)
    array_field(obj, key).map do |item|
      item.as_s? || raise Error.new("manifest #{key} must be strings")
    end
  end
end
