require "../project_registry"
require "./hint_row"

module Gori
  module Tui
    # The tags field shared by the picker's new-project form and the Project tab's Edit tags
    # prompt: committed tags drawn as `#tag` chips, a buffer being typed, and a row of the
    # host's existing tags suggested beneath it. Keys only — the caller owns the IME preedit and
    # the field focus, and stores the result through `ProjectRegistry` (whose `normalize_tags`
    # is the one rule a tag is checked against, here and on every other surface).
    class TagInput
      enum Outcome
        Handled   # the key edited the field
        Unhandled # not this field's key: the caller's (field navigation, esc)
        Submit    # ↵ with nothing left to commit: the caller saves
        Refused   # a tag `normalize_tags` refused; the reason is in `#refusal`
      end

      getter tags : Array(String)
      getter buffer = ""
      getter refusal : String? = nil
      @picked = 0
      # Only suggestions drawn in the current row can be picked.
      @visible = [] of {String, String} # tag, rendered label

      # `known` is `ProjectRegistry.tag_counts` over the host: what to suggest, most-used first.
      def initialize(@tags : Array(String), @known : Array({String, Int32}))
      end

      # The tags still worth suggesting: none already on the field, and with a buffer, the ones
      # it is a prefix of before the ones that merely contain it.
      def suggestions : Array({String, Int32})
        q = @buffer.strip.lchop('#').downcase
        return @known.dup if q.empty? && @tags.empty?
        taken = Set(String).new
        @tags.each { |tag| taken << tag.downcase }
        prefixed = [] of {String, Int32}
        rest = [] of {String, Int32}
        @known.each do |entry|
          name = entry[0].downcase
          next if taken.includes?(name)
          if name.starts_with?(q)
            prefixed << entry
          elsif name.includes?(q)
            rest << entry
          end
        end
        prefixed.concat(rest)
      end

      def visible_count : Int32
        @visible.size
      end

      def enter_submits? : Bool
        @buffer.strip.empty?
      end

      # Build this after rendering suggestions. Tab falls through to field
      # navigation in the project form when no suggestion is visible.
      def shortcut_hints(submit : String, *, form : Bool = false) : HintRow
        row = HintRow.new
        row.enter(enter_submits? ? submit : "Add", :essential)
        if visible_count > 0
          row.tab("Complete")
          row.arrows("Pick", horizontal: true) if visible_count > 1
        elsif form
          row.tab("Next")
        end
        row.arrows("Fields", :primary) if form
        if @buffer.empty? && !@tags.empty?
          row.add("Backspace", "Remove", :secondary, compact: "⌫")
        end
        row.add("Esc", "Cancel", :exit)
        row
      end

      def handle(ev : Termisu::Event::Key) : Outcome
        @refusal = nil
        key = ev.key
        if key.enter?
          enter_submits? ? Outcome::Submit : commit(@buffer)
        elsif visible_count > 0 && (key.tab? || key.left? || key.right?)
          pick(key)
        else
          edit(ev)
        end
      end

      # tab takes the picked suggestion; ←/→ move the pick.
      private def pick(key : Termisu::Input::Key) : Outcome
        return commit(@visible[@picked][0]) if key.tab?
        @picked = (@picked + (key.left? ? -1 : 1)) % @visible.size
        Outcome::Handled
      end

      def hide_suggestions : Nil
        @visible.clear
      end

      private def edit(ev : Termisu::Event::Key) : Outcome
        key = ev.key
        if key.backspace?
          if @buffer.empty?
            @tags.pop?
          else
            @buffer = @buffer[0, Screen.cluster_start(@buffer, @buffer.size - 1)]
          end
          hide_suggestions
          @picked = 0
          Outcome::Handled
        elsif (c = ev.char || key.to_char) && !c.control? && !ev.ctrl? && !ev.alt?
          return commit(@buffer) if c == ','
          @buffer += c
          hide_suggestions
          @picked = 0
          Outcome::Handled
        else
          Outcome::Unhandled
        end
      end

      # Every tag the field holds, a buffer not yet committed included — what a save stores, so
      # `↵` on another field does not drop the word still being typed. Raises like
      # `normalize_tags`.
      def final_tags : Array(String)
        ProjectRegistry.normalize_tags(@tags + [@buffer])
      end

      private def commit(raw : String) : Outcome
        @tags = ProjectRegistry.normalize_tags(@tags + [raw])
        @buffer = ""
        hide_suggestions
        @picked = 0
        Outcome::Handled
      rescue ex : Gori::Error
        @refusal = ex.message
        Outcome::Refused
      end

      # The field row from `x`: the chips, then the buffer (a live caret only while `active`).
      def render_field(screen : Screen, x : Int32, y : Int32, width : Int32, fg : Color, bg : Color,
                       active : Bool, preedit : String) : Nil
        return if width <= 0
        right = x + width
        px = x
        @tags.each do |t|
          chip = "##{t}"
          break if px + Screen.draw_width(chip) + 1 >= right # separator and at least one input cell
          px = screen.text(px, y, chip, Theme.syn_header, bg) + 1
        end
        rest = right - px
        if active
          screen.input_line(px, y, @buffer, @buffer.size, preedit, fg, bg, width: rest)
        else
          screen.text(px, y, @buffer, fg, bg, width: rest)
        end
      end

      # The suggestion row: `tag count` cells, the picked one on the selection band, and how
      # many more did not fit. Nothing when there is nothing to suggest.
      def render_suggestions(screen : Screen, x : Int32, y : Int32, width : Int32, bg : Color) : Nil
        sugg = suggestions
        hide_suggestions
        return if sugg.empty?
        right = x + width
        px = x
        sugg.each_with_index do |(t, n), i|
          cell = "#{t} #{n}"
          remaining = sugg.size - i - 1
          cell_width = Screen.display_width(cell)
          overflow_width = remaining > 0 ? "+#{remaining}".size + 3 : 0
          if px + cell_width + overflow_width > right
            more = "+#{remaining + 1}"
            screen.text(px, y, more, Theme.muted, bg) if px + Screen.display_width(more) <= right
            break
          end
          @visible << {t, cell}
          px += cell_width + 3
        end
        return if @visible.empty?

        @picked = {@picked, @visible.size - 1}.min
        px = x
        @visible.each_with_index do |(_, cell), i|
          picked = i == @picked
          px = screen.text(px, y, cell, picked ? Theme.text_bright : Theme.muted, picked ? Theme.accent_bg : bg)
          px += 3
        end
      end
    end
  end
end
