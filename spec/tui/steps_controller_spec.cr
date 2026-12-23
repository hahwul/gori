require "../spec_helper"
require "../support/tui_contract"
require "../support/checkout_origin"

private def with_steps(&)
  with_checkout_origin do |origin|
    TuiContract.with_session("stepstab") do |session|
      scenario, steps = checkout_project(session.store, session.bindings, origin.port)
      host = TuiContract::Host.new(session)
      host.tab = :steps
      ctl = Gori::Tui::StepsController.new(host)
      ctl.gap = Time::Span.zero
      ctl.on_enter
      yield ctl, session, host, steps, scenario, origin
    end
  end
end

private def frame(ctl : Gori::Tui::StepsController, w = 110, h = 30) : String
  backend = MemoryBackend.new(w, h)
  ctl.render_body(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, w, h), :body)
  (0...h).map { |y| backend.row(y) }.join('\n')
end

private def finish(ctl : Gori::Tui::StepsController) : Nil
  500.times do
    ctl.drain_events
    return unless ctl.running?
    sleep 10.milliseconds
  end
  fail "the run did not end"
end

private def cursor_on(view : Gori::Tui::StepsView, step : String, variant : String) : Nil
  row = view.steps.index!(&.label.==(step))
  view.put_cursor(row, view.columns.index!(&.label.==(variant)) + 1)
end

describe Gori::Tui::StepsController do
  it "runs a scenario and shows what each variant changed" do
    with_steps do |ctl, _, host, steps, scenario, origin|
      ctl.add_variants(scenario, [[Gori::Steps::Edit.skip(steps["pay"])], [Gori::Steps::Edit.repeat(steps["coupon"], 3)]])
      ctl.steps_run
      host.confirms.last[1].should contain("21 requests: the normal run twice, then 2 variants. All of them change state")
      frame(ctl).should contain("RUNNING")
      finish(ctl)
      origin.seen.size.should eq(21)
      host.statuses.last.should contain("2 of 2 variants answered differently")
      view = ctl.current.not_nil!
      cursor_on(view, "confirm", "no pay")
      shown = frame(ctl)
      shown.should contain("no pay")
      shown.should contain("coupon ×3")
      shown.should contain("200 ≠")
      shown.should contain("skip")
      shown.should contain("confirm · no pay vs base")
      shown.should match(/- .*paid.*true/)
      shown.should match(/\+ .*paid.*false/)
      shown.should contain("order (different on every run)")
      # The same run again asks nothing, nor does a part of it. Another variant does.
      ctl.steps_run
      finish(ctl)
      ctl.steps_run_variant
      finish(ctl)
      host.confirms.size.should eq(1)
      ctl.add_variants(scenario, [[Gori::Steps::Edit.skip(steps["cart"])]])
      ctl.steps_run_variant
      host.confirms.size.should eq(2)
      finish(ctl)
      view.runs.size.should eq(4)
    end
  end

  # The strip follows the project, so a card can outlive the scenario in front.
  it "adds a variant to the scenario the card was opened for" do
    with_steps do |ctl, session, host, steps, scenario|
      ctl.steps_new
      ctl.current.try(&.name).should eq("scenario 2")
      ctl.add_variants(scenario, [[Gori::Steps::Edit.skip(steps["pay"])]])
      ctl.current.try(&.selected_variant).try(&.label).should eq("no pay")
      session.store.delete_steps_scenario(scenario)
      ctl.add_variants(scenario, [[Gori::Steps::Edit.skip(steps["cart"])]])
      host.statuses.last.should eq("that scenario was deleted")
    end
  end

  it "selects the cell under the pointer, gap included, and keeps the column past the last one" do
    with_steps do |ctl, _, _, steps, scenario|
      ctl.add_variants(scenario, [[Gori::Steps::Edit.skip(steps["pay"])], [Gori::Steps::Edit.skip(steps["cart"])]])
      view = ctl.current.not_nil!
      lines = frame(ctl).lines
      y = lines.index!(&.includes?("STEP "))
      x = lines[y].index!("no pay")
      rect = Gori::Tui::Rect.new(0, 0, 110, 30)
      {x - 1, x, x + "no pay".size}.each do |at|
        view.put_cursor(0, 0)
        ctl.handle_click(rect, at, y + 2)
        {view.selected_step.try(&.label), view.selected_variant.try(&.label)}.should eq({"cart", "no pay"}), at.to_s
      end
      ctl.handle_click(rect, 105, y + 3)
      {view.selected_step.try(&.label), view.selected_variant.try(&.label)}.should eq({"coupon", "no pay"})
    end
  end

  it "ends a run left behind by a closed project" do
    with_steps do |ctl, session, _, steps, scenario, origin|
      ctl.add_variants(scenario, (2..15).map { |n| [Gori::Steps::Edit.repeat(steps["coupon"], n)] })
      ctl.steps_run
      # More answers than the channel holds, and nobody reading them.
      500.times { origin.seen.size > 66 ? break : sleep(10.milliseconds) }
      ctl.stop_all
      ctl.running?.should be_false
      500.times { session.store.steps_runs(scenario).empty? ? sleep(10.milliseconds) : break }
      session.store.steps_runs(scenario).first.note.should eq("stopped")
    end
  end

  it "asks whether to go on when the normal run is refused" do
    with_steps do |ctl, _, host, steps, scenario, origin|
      origin.login_status = 423
      ctl.add_variants(scenario, [[Gori::Steps::Edit.skip(steps["pay"])]])
      ctl.steps_run
      finish(ctl)
      origin.seen.size.should eq(1)
      host.statuses.last.should contain("answered 423 at login")
      frame(ctl).should contain("answered 423 at login")
      ctl.steps_run
      host.confirms.last[1].should contain("The normal run answered 423 at login last time")
      host.alt_confirms.last[3].should eq("run variants anyway")
      finish(ctl)
      # "Anyway" holds while the normal run is refused, and an older run on screen changes nothing.
      ctl.current.not_nil!.keep_going = true
      origin.login_status = 200
      ctl.steps_run
      finish(ctl)
      ctl.current.not_nil!.keep_going?.should be_false
      view = ctl.current.not_nil!
      view.show_run(view.runs.last)
      ctl.reload
      asked = host.confirms.size
      ctl.steps_run
      host.confirms.size.should eq(asked)
      finish(ctl)
    end
  end

  it "keeps the cursor on its step and variant when either list changes" do
    with_steps do |ctl, session, _, steps, scenario|
      ctl.add_variants(scenario, [[Gori::Steps::Edit.skip(steps["pay"])], [Gori::Steps::Edit.skip(steps["cart"])]])
      view = ctl.current.not_nil!
      cursor_on(view, "coupon", "no cart")
      session.store.remove_steps_item(steps["login"])
      session.store.delete_steps_variant(view.columns.find!(&.label.==("no pay")).id)
      ctl.on_external_change
      ctl.current.should be(view)
      view.selected_step.try(&.label).should eq("coupon")
      view.selected_variant.try(&.label).should eq("no cart")
      session.store.steps_items(scenario).size.should eq(4)
    end
  end

  it "keeps the variant under the cursor on a narrow screen" do
    with_steps do |ctl, _, _, _, scenario|
      view = ctl.current.not_nil!
      ctl.add_variants(scenario, Gori::Steps.skip_each(view.steps, [] of Gori::Store::StepsVariant).map(&.[1]))
      {44, 60, 80, 100}.each do |w|
        view.columns.reject(&.base?).each do |c|
          cursor_on(view, "pay", c.label)
          head = frame(ctl, w: w).lines[3]
          head.should contain(c.label[0, 5]), "#{c.label} at #{w}"
          head.rstrip.should end_with("│"), "#{c.label} at #{w}"
        end
      end
      view.put_cursor(0, 0)
      frame(ctl, w: 60).should match(/of 5 variants ›/)
    end
  end

  it "says which variants a removed step takes with it" do
    with_steps do |ctl, _, host, steps, scenario|
      ctl.add_variants(scenario, [[Gori::Steps::Edit.skip(steps["pay"])]])
      view = ctl.current.not_nil!
      view.put_cursor(4, 0)
      ctl.steps_delete
      host.confirms.last[1].should_not contain("unable to run")
      view.steps.map(&.label).should eq(%w[login cart coupon pay])
      view.put_cursor(3, 0)
      ctl.steps_delete
      host.confirms.last[1].should contain("It leaves “no pay” unable to run.")
      cursor_on(view, "cart", view.columns.last.label)
      frame(ctl).should contain("This variant cannot be sent")
      ctl.steps_delete
      view.columns.size.should eq(1)
    end
  end

  it "makes, names and deletes scenarios" do
    with_steps do |ctl, session, host, _, _|
      ctl.steps_new
      ctl.subtab_labels.should eq(["1:checkout", "2:scenario 2"])
      frame(ctl).should contain("No steps yet")
      ctl.apply_rename(ctl.current.not_nil!, " refund ")
      ctl.current.try(&.name).should eq("refund")
      ctl.request_close
      host.confirms.last[1].should contain("refund")
      ctl.subtab_labels.should eq(["1:checkout"])
      ctl.request_close
      ctl.empty?.should be_true
      session.store.repeaters_meta.size.should eq(5)
      frame(ctl).should contain("No scenarios yet")
    end
  end

  it "adds a step after the one under the cursor and moves it" do
    with_steps do |ctl, session, _, _, scenario|
      again = session.store.repeaters_meta.find!(&.name.==("coupon")).id
      ctl.add_steps(scenario, [again], 4).should be_true
      view = ctl.current.not_nil!
      view.steps.map(&.label).should eq(%w[login cart coupon pay coupon confirm])
      view.selected_step.try(&.item.position).should eq(5) # so the next one lands after it
      ctl.steps_move(1)
      view.steps.map(&.label).should eq(%w[login cart coupon pay confirm coupon])
      view.selected_step.try(&.item.position).should eq(6)
    end
  end
end
