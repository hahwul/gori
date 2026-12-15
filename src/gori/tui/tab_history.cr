require "digest/sha256"
require "../paths"
require "../project"

module Gori::Tui
  # A project window's navigation stack. No editor objects or document contents
  # survive a close. Each controller owns the cursor in its open pane.
  class TabHistory
    LIMIT = 80
    record Place, tab : Symbol, focus : Symbol

    @places = [] of Place
    @recent = [] of Symbol
    @index = -1

    def visit(tab : Symbol, focus : Symbol) : Nil
      place = Place.new(tab, focus)
      if @index >= 0 && @places[@index].tab == tab
        @places[@index] = place
        return
      end
      while @places.size > @index + 1
        @places.pop
      end
      @places << place
      @places.shift if @places.size > LIMIT
      @index = @places.size - 1
      touch(tab)
    end

    private def touch(tab : Symbol) : Nil
      @recent.delete(tab)
      @recent.unshift(tab)
    end

    def recent : Array(Symbol)
      @recent.dup
    end

    # Ignore destinations which stopped being available while the window
    # was open. A failed move leaves the current place and forward path intact.
    def move(direction : Int32, & : Symbol -> Bool) : Place?
      return unless direction == -1 || direction == 1
      index = @index + direction
      while 0 <= index < @places.size
        place = @places[index]
        if yield place.tab
          @index = index
          touch(place.tab)
          return place
        end
        index += direction
      end
      nil
    end
  end

  # Only a known tab name crosses process boundaries. Keep it outside
  # the project and its exports. A temporary window has no marker.
  module LastTab
    def self.path(db : String) : String
      File.join(Paths.home_dir, "last-tab", Digest::SHA256.hexdigest(Paths.canonical_file(db)))
    end

    def self.read(project : Project, visible : Array(Symbol)) : Symbol?
      return if project.ephemeral?
      file = path(project.db_path)
      return unless File.file?(file)
      # One token, nothing after it. A second line or a longer write is not a tab name.
      name = File.open(file) do |io|
        token = io.gets(65)
        return if token.nil? || token.bytesize > 64 || token.includes?('\n') || !io.read_byte.nil?
        token
      end
      visible.find { |tab| tab.to_s == name }
    rescue IO::Error | Gori::Error
      nil
    end

    def self.save(project : Project, tab : Symbol) : Nil
      return if project.ephemeral?
      file = path(project.db_path)
      Paths.ensure_dir(File.dirname(file))
      DurableFile.write(file, tab.to_s, perm: File::Permissions.new(0o600), inherit: false)
    rescue IO::Error | Gori::Error
      # A best-effort UI preference must never block the project close.
    end
  end
end
