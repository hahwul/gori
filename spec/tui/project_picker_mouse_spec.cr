require "../support/settings"
require "../../src/gori/tui/brand"
require "../../src/gori/tui/project_picker"
require "../support/memory_backend"

include Gori::Tui

private alias Mouse = Termisu::Event::Mouse
private alias Button = Termisu::Event::Mouse::Button

private class MouseProjectPicker < ProjectPicker
  getter commits : Int32 = 0

  def prepare : {Int32, Int32}
    backend = MemoryBackend.new(80, 24)
    @backend = backend
    @mode = :confirm
    @confirm = dialog = ConfirmDialog.new("DELETE PROJECT", "Delete this project?", confirm_label: "delete")
    dialog.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
    label = "[y] delete"
    y = backend.grid.index(&.join.includes?(label)).not_nil!
    {backend.row(y).index!(label) + 1, y + 1}
  end

  def feed(ev : Mouse) : Nil
    handle_picker_mouse(ev)
  end

  def answer_after_resize : Nil
    @backend = MemoryBackend.new(40, 13)
    handle_confirm(Termisu::Event::Key.new(Termisu::Input::Key::LowerY))
  end

  private def commit_confirmed : Nil
    @commits += 1
  end
end

describe "ProjectPicker mouse confirmation" do
  it "ignores a delete answer between resize and repaint" do
    picker = MouseProjectPicker.allocate
    picker.prepare
    picker.answer_after_resize
    picker.commits.should eq(0)
  end

  it "activates the visible Delete button only on a left press" do
    picker = MouseProjectPicker.allocate
    x, y = picker.prepare
    {Button::Right, Button::Middle, Button::Button4, Button::Button5, Button::Release}.each do |button|
      picker.feed(Mouse.new(x, y, button))
      picker.commits.should eq(0)
    end
    picker.feed(Mouse.new(x, y, Button::Left, motion: true))
    picker.commits.should eq(0)
    picker.feed(Mouse.new(x, y, Button::Left))
    picker.commits.should eq(1)
  end
end
