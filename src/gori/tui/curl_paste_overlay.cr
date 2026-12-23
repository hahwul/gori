require "./screen"
require "./theme"
require "./frame"
require "./overlay"
require "./text_area"
require "../import/curl"
require "../fuzz/template"
require "../plural"

module Gori::Tui
  # The paste box behind "Paste cURL" (Repeater) and "Import: cURL" (History), #1244.
  #
  # A BOX rather than a clipboard read, because gori has no way to read the clipboard: it
  # writes one through OSC 52 (`Clipboard`), and the read half of OSC 52 is off by default in
  # every terminal that has it — it hands the terminal's clipboard to whatever is printing, so
  # terminals ask first or refuse. The operator's own paste (⌘V / ⇧Insert) is the read that
  # works everywhere gori runs, SSH included; this card is where it lands.
  #
  # ↵ follows a shell's PS2 rule, so a hand-typed command works the way it does at a prompt:
  # it RUNS a complete command and continues an incomplete one (a trailing `\`, an open quote
  # — `Import::Shell.incomplete?`). Inside a bracketed paste every line break is a newline,
  # whatever it ends: Chrome's "Copy all as cURL" separates its commands with ` ;⏎`, and a ↵
  # that ran the first of them would scatter the rest of the paste into whatever the shell
  # restored. `pasting` is how the card knows, injected by the shell that owns the paste state.
  class CurlPasteOverlay < Overlay
    include EditorCard
    include DiscardGuard

    # Where the request goes: a new Repeater sub-tab, or History.
    getter mode : Symbol
    property pasting : Proc(Bool) = -> { false }

    # The buffer edit a first ↵ asked about, when a request in it runs a local command.
    @armed_edit = -1
    @preview_edit = -1
    @hint_edit = -1
    @incomplete = false
    @preview = ""
    @preview_ok = false

    def initialize(@mode : Symbol)
      @editor = TextArea.new("")
      @editor.wrap = true
      @opened_state = form_state
    end

    private def form_state : String
      @editor.text
    end

    def text : String
      @editor.text
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::CurlPaste
    end

    def title : String
      @mode == :history ? "IMPORT cURL" : "PASTE cURL"
    end

    def shortcut_hints : HintRow
      action = @mode == :history ? "Import" : "Open in Repeater"
      # Joining a large paste and scanning it on every blink stalls the UI.
      if @hint_edit != @editor.edits
        @incomplete = Gori::Import::Shell.incomplete?(@editor.text)
        @hint_edit = @editor.edits
      end
      action = "Continue" if pasting.call || @incomplete
      action = "Open anyway" if asked?
      HintRow.input(action, "Cancel", "Paste a curl command")
    end

    # A copied command routinely carries a large `--data-raw` body, which is the paste the
    # keystroke path is quadratic in — so the card takes it whole, as one edit.
    def accepts_bulk_paste? : Bool
      true
    end

    def paste_text(text : String) : Bool
      @discard_armed = false
      @editor.insert_text(text)
      true
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      if outcome = discard_key(ev)
        return outcome
      end
      key = ev.key
      if key.enter?
        return confirm_or_ask unless pasting.call || Gori::Import::Shell.incomplete?(@editor.text)
        @editor.insert_newline
        return :stay
      end
      edit(ev)
      :stay
    end

    # A `§…¦exec:…§` in a pasted command is live in the tab it opens, and the tab conceals the
    # chain: a command copied off a page could run a local program on the first send. So the
    # preview names it, and it takes a second ↵ over the same text. History runs nothing.
    private def confirm_or_ask : Symbol
      return :commit if asked? || @mode == :history || CurlPasteOverlay.local_command(@editor.text).nil?
      @armed_edit = @editor.edits
      @preview_edit = -1
      :stay
    end

    private def asked? : Bool
      @armed_edit == @editor.edits
    end

    # The first command a pasted request would run on send, nil when none does.
    def self.local_command(text : String) : String?
      Gori::Import::Curl.parse(text).requests.each do |req|
        Fuzz::Template.command_chains(req.text).first?.try { |chain| return Fuzz::Template.command_step(chain) }
      end
      nil
    rescue Gori::Error
      nil # `describe` and the commit say why
    end

    # The one editor keymap (`TextArea#handle_edit_key`); ↵ never reaches it, the card owns
    # that above.
    private def edit(ev : Termisu::Event::Key) : Nil
      @editor.handle_edit_key(ev)
    end

    # A click outside the card cancels (the default); inside, it places the caret.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return discard_or_ask if box.nil? || !box.contains?(mx, my)
      @discard_armed = false
      @editor.click_to_cursor(editor_rect(box), mx, my)
      :stay
    end

    def overlay_box(area : Rect) : Rect?
      area.card?(96, 22, 40, 10)
    end

    # The buffer's rect inside a drawn card — shared by `render` and the pointer entries so a
    # click lands on the row that was drawn (#587's shape).
    private def editor_rect(box : Rect) : Rect
      top = box.y + 1
      Rect.new(box.x + 2, top, box.w - 4, {(box.bottom - 3) - top, 1}.max)
    end

    # What the buffer parses to, re-parsed only when it changed: one line naming the request
    # (or how many), or the refusal the commit would give.
    def preview : {String, Bool}
      if @preview_edit != @editor.edits
        @preview, @preview_ok = CurlPasteOverlay.describe(@editor.text, @mode)
        @preview_edit = @editor.edits
        if asked? && (command = CurlPasteOverlay.local_command(@editor.text))
          @preview, @preview_ok = "↵ again opens it — sending it runs #{command}", false
        end
      end
      {@preview, @preview_ok}
    end

    # Public for the spec: the preview line for `text`, and whether it would commit to `mode`.
    # Repeater opens a sub-tab per request, capped like every batch open.
    def self.describe(text : String, mode : Symbol = :repeater) : {String, Bool}
      return {"waiting for a paste — curl 'https://…' -H '…' --data-raw '…'", false} if text.blank?
      return {"… the command continues on the next line", false} if Gori::Import::Shell.incomplete?(text)
      parsed = Gori::Import::Curl.parse(text)
      if parsed.requests.empty?
        return {"✗ #{parsed.skipped.first? || "no request"}", false}
      end
      return describe_many(parsed, mode) if parsed.requests.size > 1 || !parsed.skipped.empty?
      req = parsed.requests.first
      notes = (parsed.notes + req.notes).size
      tail = notes > 0 ? " · #{Gori.plural(notes, "note")}" : ""
      proto = req.http3? ? " (h3)" : (req.http2? ? " (h2)" : "")
      {"#{req.method} #{req.url}#{proto}#{tail}", true}
    rescue ex : Gori::Error
      {"✗ #{ex.message}", false}
    end

    # More than one request, or some refused: the count, and whether `mode` would take it —
    # History imports what it can and counts the rest, Repeater opens all or nothing and caps
    # the tab count like every batch open.
    private def self.describe_many(parsed : Gori::Import::Curl::Parsed, mode : Symbol) : {String, Bool}
      n = parsed.requests.size
      if mode == :repeater && n > Runner::BATCH_SUBTAB_CAP
        return {"✗ #{n} requests is over the #{Runner::BATCH_SUBTAB_CAP}-tab cap — use Import: cURL", false}
      end
      extra = parsed.skipped.empty? ? "" : " · #{parsed.skipped.size} refused"
      {"#{n} requests#{extra}", parsed.skipped.empty? || mode == :history}
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      unless box
        render_too_small(screen, area, "curl paste box needs a larger window")
        return
      end
      Frame.card(screen, box, title, bg: Theme.bg, border: Theme.border_focus)
      statusy = box.bottom - 2
      editor = editor_rect(box)
      if @editor.empty_for_placeholder?
        screen.text(editor.x, editor.y, "curl 'https://api.example.com/v1/items' \\", Theme.muted, Theme.bg, width: editor.w)
        screen.text(editor.x, editor.y + 1, "  -H 'Authorization: Bearer …' \\", Theme.muted, Theme.bg, width: editor.w) if editor.h > 1
        screen.text(editor.x, editor.y + 2, "  --data-raw '{\"a\":1}'", Theme.muted, Theme.bg, width: editor.w) if editor.h > 2
        screen.cursor(editor.x, editor.y)
      else
        @editor.render(screen, editor, cursor: true)
      end
      line, ok = preview
      screen.text(box.x + 2, statusy, "▶ #{line}", ok ? Theme.muted : Theme.yellow, Theme.bg, width: box.w - 4)
    end
  end
end
