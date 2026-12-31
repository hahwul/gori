require "./undo_history"

module Gori::Tui
  # Undo and redo for ONE single-line input: a `TextField`, a `/` bar, TARGET, a prompt. The
  # owner holds the text and the caret; this holds what they were.
  #
  # Typing groups as it does in `TextArea` (`push_undo` there says why): one step per word, so
  # taking back a mistyped host is one press.
  class LineUndo
    WORD_RUN = 40

    private record Step, text : String, caret : Int32 do
      def retained_bytes : Int64
        text.bytesize.to_i64
      end
    end

    @undo = [] of Step
    @redo : Array(Step)?
    # The text the newest step led to. An owner that loads another value over it (a session
    # restored, a filter picked) made the steps below about a text that is gone.
    @now : String? = nil
    # Where the next typed character has to land to join the newest step.
    @run : Int32? = nil
    @run_len = 0

    # The input went from `text` to `now`. `typed` is the character that did it, when one key did.
    def note(text : String, caret : Int32, now : String, now_caret : Int32, typed : Char? = nil) : Nil
      return if text == now
      clear unless current?(text)
      if typed && @run == caret && @run_len < WORD_RUN
        @run_len += 1
      else
        push(@undo, Step.new(text, caret))
        @run_len = 1
      end
      @redo.try &.clear
      @run = typed && !typed.whitespace? ? now_caret : nil
      @now = now
    end

    def undo(text : String, caret : Int32) : {String, Int32}?
      return nil if @undo.empty? && current?(text)
      travel(@undo, @redo ||= [] of Step, text, caret)
    end

    def redo(text : String, caret : Int32) : {String, Int32}?
      if stack = @redo
        travel(stack, @undo, text, caret)
      else
        clear unless current?(text)
        nil
      end
    end

    # The input now holds something else, or was opened again.
    def clear : Nil
      @undo.clear
      @redo.try &.clear
      @now = nil
      @run = nil
    end

    private def travel(from : Array(Step), to : Array(Step), text : String, caret : Int32) : {String, Int32}?
      clear unless current?(text)
      return nil unless step = from.pop?
      push(to, Step.new(text, caret))
      @run = nil
      @now = step.text
      {step.text, step.caret.clamp(0, step.text.size)}
    end

    private def current?(text : String) : Bool
      (now = @now).nil? || now == text
    end

    private def push(stack : Array(Step), step : Step) : Nil
      stack << step
      UndoHistory.trim(stack)
    end
  end
end
