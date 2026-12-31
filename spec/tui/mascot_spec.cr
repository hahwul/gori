require "../support/settings"
require "../../src/gori/tui/mascot"
require "../support/memory_backend"

include Gori::Tui

describe Mascot do
  it "keeps badge and expression identical in compact text and painted rows" do
    screen = MemoryBackend.new(Mascot::BAR_W, 1)
    view = Screen.new(screen)
    saved = Theme.active_name
    %w[goriday goridark].each do |name|
      Theme.apply(name)
      Theme.luma(Theme.paper).should be >= Theme.luma(Theme.soot)
      palette = Mascot.palette(:info, Theme.bg)
      Mascot::WINKS.each do |wink|
        frame = Mascot::Frame.new(wink: wink, badge: '!')
        Mascot.draw_row(view, 0, 0, frame, palette)
        screen.row(0).should eq(Mascot.bar_label(frame))
      end
    end
  ensure
    Theme.apply(saved) if saved
  end
end
