require "../settings"
require "./project_picker_layout"
require "./picker_wallpaper"

module Gori::Tui
  # One plain text drawing. Only the selected file is read. Cache the result
  # (including an error) in the view, so a redraw never needs to poll the disk.
  class CustomWallpaper
    MAX_BYTES = 64 * 1024
    MAX_COLS  = 512
    MAX_ROWS  = 256

    getter lines : Array(String)
    getter width : Int32

    private def initialize(@lines, @width)
    end

    def height : Int32
      @lines.size
    end

    # Stems are portable ASCII. Keep the distinguishing suffix visible even
    # when the field is too small for the extension and both ends of the name.
    def self.label(value : String, columns : Int32? = nil) : String
      name = Settings.custom_wallpaper_name(value)
      unless name
        return columns && value.bytesize > columns ? Screen.fit(value, columns) : value
      end
      return "#{name}.txt" unless columns && name.bytesize + 4 > columns
      return "" if columns <= 0
      extension = columns >= 7 ? ".txt" : ""
      room = columns - extension.bytesize
      return name if name.bytesize <= room
      return name[-room..] if room < 3
      head = (room - 1) // 2
      tail = room - 1 - head
      # Valid stems are ASCII, so both ends can be copied directly.
      String.build(columns + 2) do |io|
        io.write(name.to_slice[0, head])
        io << '…'
        io.write(name.to_slice[name.bytesize - tail, tail])
        io << extension
      end
    end

    def self.folder_label : String
      ENV["GORI_HOME"]?.presence ? "$GORI_HOME/wallpapers/" : "~/.gori/wallpapers/"
    end

    private def self.directory? : String?
      dir = Paths.wallpapers_dir
      dir if File.info?(dir, follow_symlinks: false).try(&.directory?)
    end

    def self.choices : Array(String)
      custom = [] of String
      if dir = directory?
        Dir.each_child(dir) do |file|
          next unless file.ends_with?(".txt")
          name = file.rchop(".txt")
          next unless Settings.valid_wallpaper_name?(name)
          next unless File.info?(File.join(dir, file), follow_symlinks: false).try(&.file?)
          custom << "custom:#{name}"
        end
      end
      Settings::PICKER_WALLPAPERS + custom.sort!
    rescue IO::Error
      Settings::PICKER_WALLPAPERS.dup
    end

    def self.load(value : String) : CustomWallpaper | String
      return "Invalid wallpaper name" unless name = Settings.custom_wallpaper_name(value)
      return "Wallpaper folder missing" unless dir = directory?
      file = "#{name}.txt"
      # Require an exact spelling on case-insensitive filesystems too.
      return "Wallpaper file missing" unless Dir.open(dir, &.each_child.includes?(file))
      io = SidecarFile.open(File.join(dir, file), "r")
      begin
        raw = String.build { |buffer| IO.copy(io, buffer, MAX_BYTES + 1) }
        parse(raw)
      ensure
        io.close
      end
    rescue SidecarFile::NotRegular
      "Use a regular .txt file"
    rescue IO::Error
      "Cannot read wallpaper file"
    end

    def self.parse(raw : String) : CustomWallpaper | String
      return "File exceeds 64 KiB" if raw.bytesize > MAX_BYTES
      # Keep slices into the input until the common margin is known.
      # Only the final, visible rows need their own strings.
      # Each span points into raw until the common indent is known.
      rows = uninitialized Bytes[MAX_ROWS]
      count = width = 0
      indent = MAX_COLS
      each_row(raw) do |line|
        return "More than #{MAX_ROWS} lines" if count == MAX_ROWS
        return "Line exceeds #{MAX_COLS} columns" if line.size > MAX_COLS
        unless Screen.printable_ascii?(line)
          return "Replace tabs with spaces" if line.includes?('\t'.ord.to_u8)
          return "Use printable ASCII only"
        end
        row, indent = trim_row(line, indent)
        width = row.size if row.size > width
        rows[count] = row
        count += 1
      end
      while count > 0 && rows[count - 1].empty?
        count -= 1
      end
      return "Empty drawing" if count.zero?
      first = 0
      while rows[first].empty?
        first += 1
      end
      lines = Array(String).new(count - first) do |i|
        row = rows[first + i]
        row.empty? ? "" : String.new(row + indent)
      end
      new(lines, width - indent)
    end

    private def self.each_row(raw : String, & : Bytes ->) : Nil
      start = raw.starts_with?('\uFEFF') ? "\uFEFF".bytesize : 0
      while start < raw.bytesize
        stop = raw.byte_index('\n', start) || raw.bytesize
        line = raw.to_slice[start...stop]
        # Only a CR followed by LF is a line ending.
        line = line[0...-1] if stop < raw.bytesize && line.last? == '\r'.ord
        start = stop + 1
        yield line
      end
    end

    # After ASCII validation the only whitespace left is an ordinary space.
    private def self.trim_row(line : Bytes, indent : Int32) : {Bytes, Int32}
      len = line.size
      while len > 0 && line[len - 1] == 32
        len -= 1
      end
      return {Bytes.empty, indent} if len == 0
      spaces = 0
      while spaces < indent && line[spaces] == 32
        spaces += 1
      end
      {line[0, len], spaces}
    end

    # Use the same card, detail and sprite bounds as the picker. Reserve the
    # last three lines for notices and hints even when they happen to be empty.
    def placement(w : Int32, h : Int32, companion : Bool = Settings.companion?, *, below : Bool = true) : Rect?
      return unless ProjectPicker.fits?(w, h)
      box, _ = ProjectPicker.card_metrics(w, h)
      side = Rect.new(0, 0, box.x - 1, h - 3)
      return side.center(width, height) if width <= side.w && height <= side.h
      return unless below

      top = box.bottom + ProjectPicker::DETAIL_ROWS
      space = Rect.new(0, top, w, h - 3 - top)
      return if width > space.w || height > space.h
      rect = space.center(width, height)
      return rect unless companion && (sprite = ProjectPicker.companion_place(w, h))
      avoid_companion(rect, top, sprite)
    end

    private def avoid_companion(rect : Rect, top : Int32, sprite : Rect) : Rect?
      right = sprite.x - 1 # The companion's plate extends one column to the left.
      return rect if rect.bottom <= sprite.y || rect.right <= right
      return Rect.new(right - width, rect.y, width, height) if width <= right
      # A landscape too wide to sit beside her can still fit just above her.
      Rect.new(rect.x, sprite.y - height, width, height) if sprite.y - height >= top
    end

    def draw(screen : Screen, rect : Rect, frame : Int32) : Nil
      return if frame <= 0
      fade = {frame / PickerWallpaper::FADE, 1.0}.min
      bg = Theme.bg
      ink = Theme.blend(Theme.focus_gold, bg, 0.65 * fade)
      top = {0, -rect.y.to_i64}.max
      bottom = {height, screen.height.to_i64 - rect.y}.min
      left = {0, -rect.x.to_i64}.max
      right = {width, screen.width.to_i64 - rect.x}.min
      return if top >= bottom || left >= right
      (top.to_i...bottom.to_i).each do |y|
        line = @lines[y]
        (left.to_i...{right.to_i, line.bytesize}.min).each do |x|
          byte = line.byte_at(x)
          screen.cell(rect.x + x, rect.y + y, byte.chr, ink, bg) unless byte == 32
        end
      end
    end
  end
end
