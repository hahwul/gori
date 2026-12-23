require "../../src/gori/tui/read_pane"
require "./memory_backend"

# The scroll gauge lives on the border, one column beyond the content.
def render_pane(pane : Gori::Tui::ReadPane, w = 40, h = 6, focused = true,
                styled_at : (Int32 -> Gori::Tui::Highlight::Line)? = nil) : MemoryBackend
  backend = MemoryBackend.new(w + 1, h)
  pane.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, w, h), focused, styled_at)
  backend
end
