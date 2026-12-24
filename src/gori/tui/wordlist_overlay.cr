require "./screen"
require "./theme"
require "./frame"
require "./text_field"
require "./path_complete"
require "./overlay"
require "../wordlist_catalog"

module Gori::Tui
  # Pick a wordlist: one path field over the operator's saved lists, favorites and recents
  # (`PathComplete` with the wordlist history on, as the Fuzzer's payload form has it). What
  # the list is for rides in as the title, the blurb and `on_commit`, which reads `path`.
  class WordlistOverlay < Overlay
    getter title : String

    def initialize(@title : String, @blurb : String)
      @field = TextField.new("")
      @complete = PathComplete.new(wordlist_history: true)
      @error = nil.as(String?)
      @complete.refresh("") # the saved lists are the answer most often, so they are up at once
    end

    # A path, or the name of a saved list; not stripped, as a file name may end in a space.
    def path : String
      WordlistCatalog.expand_home(@field.value)
    end

    # --- Overlay contract (see overlay.cr) -----------------------------------
    def key : OverlayKind
      OverlayKind::Wordlist
    end

    def text_fields : Array(TextField)
      [@field]
    end

    def shortcut_hints : HintRow
      HintRow.path(@complete, "Start")
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key
      case
      when key.escape?
        return :cancel unless @complete.open?
        @complete.close
      when key.tab?, key.enter?   then return accept(key)
      when key.up?, key.back_tab? then move(-1)
      when key.down?              then move(1)
      else
        before = @field.value
        @field.handle_edit_key(ev)
        if @field.value != before
          @error = nil
          @complete.refresh(@field.value)
        end
      end
      :stay
    end

    # ↵ on a listed file starts with it; on a folder it opens the folder. With no list up it
    # takes the path as typed. A list that is not there keeps the card up and says so.
    private def accept(key : Termisu::Input::Key) : Symbol
      if @complete.open? && (pick = @complete.accept)
        insert, dir = pick
        @field.set(insert)
        if dir
          @complete.refresh(insert)
          return :stay
        end
        @complete.close
      end
      return :stay unless key.enter?
      return :commit if File.file?(WordlistCatalog.resolve_path(path))
      @error = path.empty? ? "type a path or pick a list" : "no such wordlist"
      :stay
    rescue ex : File::Error | ArgumentError
      @error = ex.message
      :stay
    end

    def move(d : Int32) : Nil
      @complete.move(d) if @complete.open?
    end

    def set_preedit(text : String) : Nil
      @field.set_preedit(text)
    end

    # --- rendering -----------------------------------------------------------
    LABEL_W = 8

    def overlay_box(area : Rect) : Rect?
      area.card?(76, 14, 40, 8)
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area) || return Overlay.too_small(screen, area, "wordlist needs a larger window")
      Frame.card(screen, box, @title, bg: Theme.bg, border: Theme.border_focus)
      line = @error || @blurb
      screen.text(box.x + 2, box.y + 1, line, @error ? Theme.red : Theme.muted, Theme.bg, width: box.w - 4)
      y = box.y + 3
      screen.fill(Rect.new(box.x + 1, y, box.w - 2, 1), Theme.accent_bg)
      screen.text(box.x + 2, y, "List", Theme.text_bright, Theme.accent_bg)
      vx = box.x + 2 + LABEL_W
      @field.render(screen, vx, y, {box.right - 2 - vx, 1}.max, true, Theme.text_bright, Theme.accent_bg)
      @complete.render(screen, vx, y + 1, box.inset(1, 1)) if @complete.open?
    end
  end
end
