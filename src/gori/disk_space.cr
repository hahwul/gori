# Space available to this user on the volume holding an existing project.
# Used only when opening a compression confirmation, never on a redraw.
module Gori::DiskSpace
  {% if flag?(:win32) %}
    @[Link("kernel32")]
    lib Kernel32
      fun GetDiskFreeSpaceExW(directory : UInt16*, available : UInt64*, total : UInt64*, free : UInt64*) : Int32
    end
  {% end %}

  def self.available(path : String) : Int64?
    file = File.realpath(path)
    {% if flag?(:win32) %}
      bytes = 0_u64
      # GetDiskFreeSpaceExW requires the trailing separator on UNC roots.
      directory = File.dirname(file)
      directory += "\\" unless directory.ends_with?('\\')
      dir = directory.to_utf16
      return nil if Kernel32.GetDiskFreeSpaceExW(dir, pointerof(bytes), nil, nil) == 0
      bytes.to_i64 if bytes <= Int64::MAX
    {% else %}
      # POSIX df avoids binding a different statvfs ABI on each target. Use a
      # system binary, no shell, and one absolute operand even for odd paths.
      df = {"/bin/df", "/usr/bin/df", "/run/current-system/sw/bin/df"}.find { |p| File::Info.executable?(p) }
      return nil unless df
      output = IO::Memory.new
      status = Process.run(df, ["-Pk", file], env: {"LC_ALL" => "C"}, clear_env: true, output: output)
      parse_df(output.to_s) if status.success?
    {% end %}
  rescue IO::Error | ArgumentError
    nil
  end

  # Both names can contain spaces. Locate the numeric columns before Capacity.
  def self.parse_df(output : String) : Int64?
    row = output.lines[1]?
    return unless row
    match = /\s+\d+\s+-?\d+\s+(-?\d+)\s+-?\d+%\s+/.match(row)
    return unless match
    blocks = match[1].to_i64?
    return unless blocks && blocks <= Int64::MAX // 1024
    Math.max(blocks, 0_i64) * 1024
  end
end
