require "../spec_helper"
require "../support/tui_contract"

private def filter(view : Gori::Tui::DomView, text : String) : Nil
  view.filter.clear
  view.filter.start
  text.each_char { |c| view.filter.handle_key(TuiContract.plain(c)) }
  view.refilter
end

private def entry(value : String, kind = Gori::Dom::Kind::Sink, message = "") : Gori::Dom::Entry
  Gori::Dom::Entry.new(kind, "https://a.test/p", "https://a.test/p?q=1", "innerHTML", "hash",
    "https://a.test/a.js:1:1", value, value.size.to_i64, "", "https://b.test", message, 1_i64)
end

describe Gori::Tui::DomView do
  it "matches full values, Unicode and text spanning fields with a reused filter" do
    with_store do |store|
      store.record_dom_events("a.test", [entry("x" * 1000 + "ÄPFEL")])
      view = Gori::Tui::DomView.new(Gori::Dom::Kind::Sink)
      view.reload(store)
      filter(view, "äpfel")
      view.rows.size.should eq(1)
      filter(view, "missing")
      view.rows.should be_empty
      filter(view, "INNERHTML HASH")
      view.rows.size.should eq(1)
      rows = view.rows
      view.filter.handle_key(TuiContract.key(Termisu::Input::Key::Left))
      view.refilter
      view.rows.should be(rows)
      view.filter.clear
      view.refilter
      view.rows.size.should eq(1)
    end
  end

  it "rechecks the same query after a value update or deletion" do
    with_store do |store|
      store.record_dom_events("a.test", [entry("old")])
      view = Gori::Tui::DomView.new(Gori::Dom::Kind::Sink)
      view.reload(store)
      filter(view, "new")
      view.rows.should be_empty
      store.record_dom_events("a.test", [entry("NEW")])
      view.refresh(store)
      view.rows.map(&.value).should eq(["NEW"])
      view.copy_text[0].should eq("NEW")
      store.delete_dom_event(view.rows.first.id)
      view.refresh(store)
      view.rows.should be_empty
      view.selected.should be_nil
    end
  end

  it "rechecks changed listener messages" do
    with_store do |store|
      kind = Gori::Dom::Kind::Listener
      store.record_dom_events("a.test", [entry("handler", kind, "first")])
      view = Gori::Tui::DomView.new(kind)
      view.reload(store)
      filter(view, "first")
      view.rows.size.should eq(1)
      store.record_dom_events("a.test", [entry("handler", kind, "second")])
      view.refresh(store)
      view.rows.should be_empty
      filter(view, "SECOND")
      view.rows.map(&.message).should eq(["second"])
    end
  end
end
