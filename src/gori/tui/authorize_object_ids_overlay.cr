require "./screen"
require "./theme"
require "./frame"
require "./text_field"
require "./overlay"
require "../authorize/object_ids"
require "../plural"
require "../store/models"

module Gori::Tui
  # The Authorize tab's object id form (#2308): which part of the request holds the id, and
  # each identity's own one. The button names how many requests it sends, because ↵ on it sends
  # them.
  class AuthorizeObjectIdsOverlay < FormOverlay
    LABEL_MAX = 20

    @position_idx : Int32
    @fields : Array(TextField)

    # `test` nil starts a new one: the likeliest position, the captured id for the baseline.
    def initialize(@detail : Store::FlowDetail, @identities : Array(Authorize::Identity),
                   @positions : Array(Authorize::ObjectIds::Position), test : Authorize::ObjectIds::Test? = nil)
      start = test.try(&.position) || Authorize::ObjectIds.likely(@positions)
      @position_idx = @positions.index(start) || 0
      owned = test.try(&.owners.to_h)
      @fields = @identities.map do |i|
        TextField.new(owned ? owned.fetch(i.name, "") : (i.baseline? ? position.value : ""))
      end
      # Straight to the one thing a new test cannot know: another identity's id.
      @sel = test ? 1 : (first_blank_row || 1)
      @opened_state = form_state
    end

    private def form_state : String
      "#{super}|#{@position_idx}"
    end

    def position : Authorize::ObjectIds::Position
      @positions[@position_idx]
    end

    def key : OverlayKind
      OverlayKind::AuthorizeObjectIds
    end

    def title : String
      "OBJECT IDS"
    end

    def card_title : String
      "TEST OBJECT IDS"
    end

    def too_small_what : String
      "object id form needs a larger window"
    end

    def text_fields : Array(TextField)
      @fields
    end

    # position · one id per identity · the button
    def row_count : Int32
      @fields.size + 2
    end

    private def text_field_for(row : Int32) : TextField?
      row > 0 ? @fields[row - 1]? : nil
    end

    private def first_blank_row : Int32?
      @fields.index(&.value.strip.empty?).try(&.+(1))
    end

    def shortcut_hints : HintRow
      form_hints("Cancel", options: @sel == 0)
    end

    private def enter_action : String
      return "Next" unless enter_commits?
      blocking_row ? "Fix" : "Send"
    end

    # The baseline's id follows the position while it is still the captured one, and leaves a
    # typed one alone.
    def adjust(d : Int32) : Nil
      before = position.value
      @position_idx = (@position_idx + d) % @positions.size
      if (i = @identities.index(&.baseline?)) && @fields[i].value == before
        @fields[i].set(position.value)
      end
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      if outcome = discard_key(ev)
        return outcome
      end
      return :stay if field_nav?(ev)
      return cycler_key(ev.key) if @sel == 0
      if on_save_row?
        return :commit if ev.key.enter? || ev.key.space?
        return :stay
      end
      text_row_key(ev, commit: false)
    end

    # The test these fields describe. Raises `ObjectIds::Invalid` when they describe none.
    def build_test : Authorize::ObjectIds::Test
      values = @identities.map_with_index { |i, n| {i.name, @fields[n].value.strip} }
      Authorize::ObjectIds::Test.build(position, values, @identities)
    end

    # Why nothing can be sent, and the row to fix it on; nil when it can.
    private def problem : {Int32, String}?
      seen = Set(String).new
      @fields.each_with_index do |f, i|
        id = f.value.strip
        next if id.empty?
        return {i + 1, "no spaces in an id"} unless Proxy::Codec::Http1.request_token_safe?(id)
        return {i + 1, "that id is given twice"} unless seen.add?(id)
      end
      return {first_blank_row || 1, "enter another identity's id"} if seen.size < 2
      if Authorize::ObjectIds.skip_reason(@detail, build_test, @identities)
        return {0, "these identities send the same request"}
      end
      nil
    end

    private def blocking_row : Int32?
      problem.try(&.[0])
    end

    private def save_refusal : String
      problem.try(&.[1]) || ""
    end

    def commit_blocker : String?
      return nil unless found = problem
      @sel = found[0]
      "not sent — #{found[1]}"
    end

    def save_label : String
      if found = problem
        return "[ #{found[1]} ]"
      end
      "[ Send #{Gori.plural(build_test.send_count(@detail, @identities), "GET request")} ]"
    end

    # The request on a line of its own above the rows, so the card is two taller than a plain
    # form.
    def overlay_box(area : Rect) : Rect?
      natural = row_count + 5
      area.card?(RULE_FORM_W, natural, RULE_FORM_MIN_W, {RULE_FORM_MIN_H, natural}.min)
    end

    private def first_row_y(box : Rect) : Int32
      box.y + 3
    end

    private def draw_head(screen : Screen, box : Rect) : Nil
      screen.text(box.x + 3, box.y + 1, "#{@detail.row.method} #{@detail.row.url}", Theme.text_bright, Theme.panel,
        width: {box.w - 5, 0}.max)
    end

    private def label_width : Int32
      widest = @identities.max_of? { |i| Screen.draw_width(i.name) } || 0
      {widest, Screen.draw_width("id in")}.max.clamp(0, LABEL_MAX) + 2
    end

    def draw_row_body(screen : Screen, box : Rect, i : Int32, py : Int32,
                      x : Int32, bg : Color, fg : Color, sel : Bool) : Nil
      right = box.right - 2
      vx = {x + label_width, right - 3}.min
      if i == 0
        options = @positions.map { |p| "#{p.label} · #{p.value}" }
        # The chips pad themselves a column; back that out so the value lines up with the ids.
        pad = Frame.options_fit?(options, right - vx + 1 - (sel ? Frame::OPTION_CUE_WIDTH : 0)) ? 1 : 0
        Frame.option_cycle(screen, x, py, right, bg, "id in:", options, @position_idx, sel, value_x: vx - pad)
      elsif field = text_field_for(i)
        screen.text(x, py, "#{@identities[i - 1].name}:", Theme.muted, bg, width: vx - x - 1)
        field.render(screen, vx, py, {right - vx, 3}.max, sel, fg, bg)
        if field.value.empty? && field.preedit.empty?
          ex = sel ? vx + 1 : vx
          screen.text(ex, py, "blank = not in this test", Theme.muted, bg, width: {right - ex, 0}.max)
        end
      else
        screen.text(x, py, save_label, problem ? Theme.muted : Theme.accent, bg, Attribute::Bold, width: {right - x, 0}.max)
      end
    end
  end
end
