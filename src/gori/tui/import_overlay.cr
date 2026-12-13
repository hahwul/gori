require "./screen"
require "./theme"
require "./frame"
require "./text_field"
require "./path_complete"
require "./overlay"
require "../import"

module Gori::Tui
  # Centered popup collecting the source path for palette → "Import: HAR / URLs /
  # OpenAPI / …". One path field with an inline PathComplete dropdown — CAImportOverlay's
  # shape minus its second field.
  #
  # This REPLACED a one-row prompt on the status bar. A filesystem path is long and the
  # status row is the dimmest, most cramped strip in the UI: the input got whatever was
  # left after the prefix and hint, and the completion dropdown had to be drawn ABOVE
  # the row (`rect.y - 9`) because there was nothing below it. Centered, the path gets a
  # full card width and the dropdown hangs under the field where it belongs.
  #
  # On the polymorphic Overlay seam (see overlay.cr): the Runner dispatches key/click/
  # wheel/preedit/render/title/hint here generically, and the import itself is injected
  # as `on_commit` at the open-site (Runner#open_import), which reads `path`/`kind`.
  #
  # It defines no handle_click: the base default (click inside → stay, outside → dismiss)
  # already IS this form's behaviour, since the one field is always focused and there is
  # nothing else to select. Picking a dropdown row by mouse would mean inverting
  # PathComplete's private scroll window; it is keyboard-only in the CA import popup too,
  # so this stays consistent rather than special-casing one call site of a shared widget.
  class ImportOverlay < Overlay
    getter kind : Symbol

    def initialize(@kind : Symbol)
      @field = TextField.new("")
      @endpoint_field = TextField.new("")
      @entering_endpoint = false
      @path_complete = PathComplete.new
    end

    def path : String
      @field.value.strip
    end

    def endpoint : String?
      @kind == :graphql ? @endpoint_field.value.strip : nil
    end

    private def active_field : TextField
      @entering_endpoint ? @endpoint_field : @field
    end

    # The source format, for the card title and the Runner's result toast — one source
    # so the popup, the toast and `gori run import` can't disagree about what was imported.
    def label : String
      @kind == :project_archive ? "project archive" : Import.label(@kind)
    end

    private def blurb : String
      case @kind
      when :project_archive then "Read a project archive and add it to this machine's project list."
      when :har             then "Load flows from a browser or proxy HAR export into History."
      when :urls            then "Load a text file of URLs into History — one URL per line."
      when :oas             then "Build request templates from an OpenAPI spec into History."
      when :postman         then "Build request templates from a Postman Collection v2 export."
      when :insomnia        then "Build request templates from an Insomnia v4 JSON export."
      when :burp            then "Load saved Burp items into History — request and response, byte-exact."
      when :graphql         then "Build query/mutation templates from introspection JSON; sends nothing."
      when :wsdl            then "Build request templates from a WSDL 1.1 service — one per operation."
      else                       "Load flows into History."
      end
    end

    # --- Overlay contract (see overlay.cr) -----------------------------------
    def key : OverlayKind
      OverlayKind::Import
    end

    # The focus badge names the SOURCE FORMAT, not just "IMPORT" — the same `label` the
    # card title and the result toast read, so the three can't disagree.
    def title : String
      "IMPORT #{label}"
    end

    # The single-line fields the pointer can reach — see `Overlay#text_fields`. Listing them
    # is the whole opt-in: caret placement on a press, drag to extend, double-click for a
    # word, all inverted by the field against the geometry `render` last drew it at.
    def text_fields : Array(TextField)
      [active_field]
    end

    def shortcut_hints : HintRow
      unless @entering_endpoint
        return HintRow.path(@path_complete, @kind == :graphql ? "Continue" : "Import")
      end
      row = HintRow.new
      row.note("Endpoint URL")
      row.enter("Import", :essential) unless @endpoint_field.value.strip.empty?
      row.add("Esc", "Back", :exit)
      row
    end

    # --- input ---------------------------------------------------------------
    # :commit when the user submits, :cancel on esc, else :stay.
    def handle_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key

      return escape_key if key.escape?

      if @entering_endpoint
        return @endpoint_field.value.strip.empty? ? :stay : :commit if key.enter?
        @endpoint_field.handle_edit_key(ev)
        return :stay
      end

      return path_key(key) if key.tab? || key.enter?

      if key.back_tab? || key.up?
        @path_complete.move(-1) if @path_complete.open?
        return :stay
      end
      if key.down?
        @path_complete.move(1) if @path_complete.open?
        return :stay
      end

      edit_path_key(ev)
    end

    private def edit_path_key(ev : Termisu::Event::Key) : Symbol
      before = @field.value
      @field.handle_edit_key(ev)
      @path_complete.refresh(@field.value) if @field.value != before # keep the dropdown in lockstep on edits only
      :stay
    end

    # Escape undoes one step: endpoint → path, then dropdown → card → dismiss.
    private def escape_key : Symbol
      if @entering_endpoint
        @entering_endpoint = false
      elsif @path_complete.open?
        @path_complete.close
      else
        return :cancel
      end
      :stay
    end

    private def path_key(key : Termisu::Input::Key) : Symbol
      result = commit_or_complete(key)
      return result unless result == :commit && @kind == :graphql && !path.empty?
      @path_complete.close
      @entering_endpoint = true
      :stay
    end

    # ↹/↵ with the dropdown up accepts the highlighted entry: a directory keeps the list
    # open so the user can keep drilling, a file closes it — and ↵ landing on a file
    # commits in that same keystroke rather than making the user press it twice (carried
    # over from the old bottom prompt). With no dropdown up, ↵ submits what was typed.
    private def commit_or_complete(key : Termisu::Input::Key) : Symbol
      if @path_complete.open? && (res = @path_complete.accept)
        insert, is_dir = res
        @field.set(insert)
        if is_dir
          @path_complete.refresh(insert)
        else
          @path_complete.close
          return :commit if key.enter?
        end
        return :stay
      end
      key.enter? ? :commit : :stay
    end

    def set_preedit(text : String) : Nil
      active_field.set_preedit(text)
    end

    # Wheel support — the Runner routes a scroll here, and the only scrollable thing is
    # the completion list.
    def move(d : Int32) : Nil
      @path_complete.move(d) if !@entering_endpoint && @path_complete.open?
    end

    # --- rendering -----------------------------------------------------------
    LABEL_W = 8 # value column offset ("Path" + padding)

    # Tall enough (14) that PathComplete's 8-row cap fits under the field instead of
    # being clipped; `area` still wins on a short terminal.
    def overlay_box(area : Rect) : Rect?
      area.card?(76, 14, 40, 8)
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      unless box
        unless area.empty?
          screen.text(area.x + 1, area.y, "import needs a larger window · esc to close",
            Theme.muted, Theme.bg)
        end
        return
      end
      Frame.card(screen, box, "IMPORT #{label.upcase} · #{@entering_endpoint ? "endpoint URL" : "source path"}", bg: Theme.bg,
        border: Theme.border_focus)
      screen.text(box.x + 2, box.y + 1, blurb, Theme.muted, Theme.bg, width: box.w - 4)
      render_field(screen, box)
      render_dropdown(screen, box)
    end

    # The single field is always focused (there's nowhere else to go), so it always
    # carries the focus band — no "which row am I on?" ambiguity to resolve.
    private def render_field(screen : Screen, box : Rect) : Nil
      y = field_y(box)
      screen.fill(Rect.new(box.x + 1, y, box.w - 2, 1), Theme.accent_bg)
      screen.text(box.x + 2, y, @entering_endpoint ? "URL" : "Path", Theme.text_bright, Theme.accent_bg)
      vx = value_x(box)
      vw = {box.right - 2 - vx, 1}.max
      active_field.render(screen, vx, y, vw, true, Theme.text_bright, Theme.accent_bg)
    end

    private def render_dropdown(screen : Screen, box : Rect) : Nil
      return unless !@entering_endpoint && @path_complete.open?
      @path_complete.render(screen, value_x(box), field_y(box) + 1, box.inset(1, 1))
    end

    private def field_y(box : Rect) : Int32
      box.y + 3
    end

    private def value_x(box : Rect) : Int32
      box.x + 2 + LABEL_W
    end
  end
end
