require "./screen"
require "./theme"
require "./frame"
require "./fmt"
require "./highlight"
require "./read_pane"
require "./evidence_viewer"
require "../authorize/engine"
require "../env"
require "../proxy/codec/http1"

module Gori::Tui
  # One Authorize result opened large: the REQUEST or the RESPONSE of one identity, under the
  # identity table the view draws above it (`AuthorizeView#render_open`).
  #
  # The identity changes under it on ⇥ while the pane and the reader's place stay, which is the
  # whole point of opening one: two answers to the same request are compared line against line.
  class AuthorizeDetail
    PANES = [:request, :response]

    # Chips and the rule under them.
    CHROME_ROWS = 2

    # One message pane: its text, and where the reader left off in it.
    private class Side
      getter read = ReadPane.new(gutter: true, wrap: true)
      getter lines = [] of Highlight::Line
      # What `lines` was built from, matched by identity (`AuthorizeDetail.same_bytes?`), and
      # the theme its colours came from.
      @source : {Bytes?, Bytes?, String?, UInt32}? = nil
      # The place asked for, and the one the first draw after a swap settled on. A short answer
      # pulls the caret up; while the reader has not moved since, the next identity still opens
      # at the line they were on.
      @want : ReadPane::Place? = nil
      @settled : ReadPane::Place? = nil

      def show(head : Bytes?, body : Bytes?, note : String?, & : -> Array(Highlight::Line)) : Nil
        return if (had = @source) && had[2] == note && had[3] == Theme.revision &&
                  AuthorizeDetail.same_bytes?(had[0], head) && AuthorizeDetail.same_bytes?(had[1], body)
        if @source
          now = @read.place
          @want = now unless @want && now == @settled
        end
        @source = {head, body, note, Theme.revision}
        @lines = yield
        lines = @lines
        @read.source(lines.size, ->(i : Int32) { (l = lines[i]?) ? Highlight.plain(l) : "" })
        @want.try { |at| @read.place = at }
        @settled = nil
      end

      def render(screen : Screen, rect : Rect, focused : Bool) : Nil
        lines = @lines
        @read.render(screen, rect, focused, ->(i : Int32) { lines[i]? || Highlight::Line.new })
        @settled ||= @read.place
      end
    end

    getter pane : Symbol = :response
    @text_rect = Rect.new(0, 0, 0, 0)
    @chips = [] of {Symbol, Int32, Int32}
    @chip_y = -1

    def initialize
      @sides = {request: Side.new, response: Side.new}
    end

    def read : ReadPane
      side.read
    end

    def show_pane(pane : Symbol) : Nil
      return if pane == @pane || !PANES.includes?(pane)
      read.clear_selection
      @pane = pane
    end

    def search_hl=(query : String) : Nil
      @sides.each_value(&.read.search_hl=(query))
    end

    # Point both panes at `trial`. Cheap when nothing changed: the view calls it every frame.
    def load(trial : Authorize::Trial) : Nil
      @sides[:request].show(trial.request, nil, nil) do
        head, body = Env.split_head_body(trial.request)
        EvidenceViewer.message_lines(head, body, true)
      end
      note = AuthorizeDetail.no_response_note(trial)
      @sides[:response].show(trial.response_head, trial.response_body, note) do
        if head = trial.response_head
          EvidenceViewer.message_lines(head, trial.response_body, false)
        else
          [[Highlight::Span.new("(#{note})", Theme.muted)] of Highlight::Span]
        end
      end
    end

    # Why there is no response to read, or nil when there is one.
    def self.no_response_note(trial : Authorize::Trial) : String?
      return if trial.response_head
      return "not sent: this identity leaves the request as it is" if trial.verdict.no_effect?
      (error = trial.summary.error) ? "no response: #{error.scrub}" : "no response"
    end

    # The shown message as text, whole: `y` with nothing selected.
    def pane_text(trial : Authorize::Trial) : String
      if @pane == :request
        EvidenceViewer.pane_text(*Env.split_head_body(trial.request))
      else
        EvidenceViewer.pane_text(trial.response_head, trial.response_body)
      end
    end

    # --- render ---------------------------------------------------------------

    def render(screen : Screen, rect : Rect, trial : Authorize::Trial, focused : Bool) : Nil
      load(trial)
      @chips.clear
      @chip_y = rect.y
      @text_rect = Rect.new(rect.x + 1, rect.y + CHROME_ROWS, {rect.w - 2, 0}.max, {rect.h - CHROME_ROWS, 0}.max)
      return if rect.empty?
      x = rect.x + 1
      PANES.each do |pane|
        label = " #{pane.to_s.upcase} "
        @chips << {pane, x, label.size}
        x = Frame.chip(screen, x, rect.y, label, pane == @pane) + 1
      end
      if notice = notice(trial)
        screen.text(x + 1, rect.y, notice[0], notice[1], Theme.bg, width: {rect.right - x - 1, 0}.max)
      end
      Frame.inner_divider(screen, rect, rect.y + 1, border: Frame.pane_border(focused))
      side.render(screen, @text_rect, focused)
      render_stats(screen, rect, trial)
    end

    # What the reader has to know about this answer before trusting the text under it. An error
    # with no response at all is the text (`no_response_note`).
    private def notice(trial : Authorize::Trial) : {String, Color}?
      if (error = trial.summary.error) && trial.response_head
        {error.scrub, Theme.red}
      elsif trial.exchange.try(&.incomplete)
        {"incomplete: this is not the whole body", Theme.yellow}
      elsif note = trial.note
        {note, Theme.yellow}
      end
    end

    # The exchange's facts on the pane's bottom border, as the History detail states them.
    private def render_stats(screen : Screen, rect : Rect, trial : Authorize::Trial) : Nil
      return if rect.w < 12
      pad = Highlight::Span.new(" ", Theme.muted)
      Highlight.draw(screen, rect.x + 1, rect.bottom, [pad] + stats_line(trial) + [pad], width: rect.w - 2)
    end

    private def stats_line(trial : Authorize::Trial) : Highlight::Line
      sep = Highlight::Span.new(" · ", Theme.muted)
      meta = trial.meta
      color = meta.errored? ? Theme.red : Theme.status_color(meta.status)
      line = [Highlight::Span.new(meta.status_text, color, Attribute::Bold)]
      resp = trial.response_head.try { |head| Proxy::Codec::Http1.parse_response_head(head) rescue nil }
      line << sep << Highlight::Span.new(resp.version, Theme.text_bright) if resp && !resp.version.empty?
      if size = meta.size
        line << sep << Highlight::Span.new("res ", Theme.muted) << Highlight::Span.new(Fmt.size(size), Theme.text_bright)
      end
      line << sep << Highlight::Span.new(Fmt.dur(meta.duration_us), Theme.text_bright) if meta.duration_us
      type = resp.try(&.headers.get?("content-type")).try(&.split(';', 2)[0].strip)
      line << sep << Highlight::Span.new(type.scrub, Theme.muted) if type && !type.empty?
      line
    end

    # --- mouse, against the geometry the last frame drew -----------------------

    def chip_at(mx : Int32, my : Int32) : Symbol?
      return unless my == @chip_y
      @chips.find { |(_, x, w)| mx >= x && mx < x + w }.try(&.first)
    end

    # Did the press land in the text? Only then does the motion after it select.
    def click(mx : Int32, my : Int32) : Bool
      return false unless my >= @text_rect.y && my < @text_rect.bottom
      read.click(@text_rect, mx, my, selecting: false)
      true
    end

    def drag(mx : Int32, my : Int32) : Nil
      read.click(@text_rect, mx, my, selecting: true)
    end

    def select_word(mx : Int32, my : Int32) : Bool
      return false if my < @text_rect.y || my >= @text_rect.bottom
      read.select_word(@text_rect, mx, my)
    end

    private def side : Side
      @sides[@pane == :request ? :request : :response]
    end

    # The same buffer, not equal content, which would cost what the memo saves. The memo holds
    # the slices, so a matched buffer cannot be freed and its address reused.
    def self.same_bytes?(a : Bytes?, b : Bytes?) : Bool
      return a.nil? && b.nil? unless a && b
      a.to_unsafe == b.to_unsafe && a.size == b.size
    end
  end
end
