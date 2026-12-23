require "./text_area"
require "./text_read_state"
require "../fuzz/template"
require "../plural"

module Gori::Tui
  # The selected text of a request pane as the bytes it stands for, and the way to put other
  # bytes in its place. `ReadEdit` replays keystrokes and cannot do this one: a paste carries
  # line breaks without their CR, and a typed `§` is judged against the buffer before the cut.
  #
  #   * Line endings are the buffer's own, so a selected CRLF is two bytes. A head line typed by
  #     hand holds a bare LF that `Env.expand_wire` sends as CRLF, and reads as CRLF here.
  #   * In a pane whose `§…§` are positions, an escaped `§§` is the one character it sends, and
  #     one in the new text is escaped again.
  class SelectionEdit
    TOUCHES_MARKER = "the selection touches a § marker — select text inside or outside it"
    BREAKS_MARKER  = "the result would break a § marker — nothing changed"
    SAME_TEXT      = "the result is the same text — nothing changed"

    # The text to work on; nil when the selection takes part of a marker's own syntax.
    getter text : String?

    # `after` is the pane's own work after an edit (Content-Length, the dirty flag).
    def self.at(area : TextArea, read : TextReadState, reading : Bool, *, request : Bool,
                markers : Bool, after : Proc(Nil)) : self?
      span = reading ? read.selection_span(area) : area.selection_span
      new(area, read, reading, span, request, markers, after) if span
    end

    def initialize(@area : TextArea, @read : TextReadState, @reading : Bool,
                   @span : {Int32, Int32, Int32, Int32}, request : Bool, @markers : Bool, @after : Proc(Nil))
      @head, @raw, @tail = @area.wire_cut(@span, request)
      @text = @markers ? Fuzz::Template.span_value(whole, @head.size, @head.size + @raw.size) : @raw
    end

    # One undo step. In READ the result is left selected, so encoding it again needs no second
    # selection. Returns the status line.
    def replace(text : String) : String
      piece = @markers ? Fuzz::Template.span_with_value(whole, @head.size, @head.size + @raw.size, text) : text
      return BREAKS_MARKER unless piece
      return SAME_TEXT if piece == @raw
      lines, _ = TextArea.split_wire("#{@head}#{piece}")
      @area.replace_all("#{@head}#{piece}#{@tail}", lines.sum(&.size) + lines.size - 1)
      @area.set_preedit("")
      y, x = @area.cy, @area.cx
      @after.call
      if @reading
        @read.sync_from(@area)
        @read.cursor.select_range(@span[0], @span[1], y, x)
      end
      "replaced #{Gori.plural(@text.try(&.size) || 0, "char")} with #{text.size}"
    end

    private def whole : String
      "#{@head}#{@raw}#{@tail}"
    end
  end
end
