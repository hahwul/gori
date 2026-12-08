require "../spec_helper"
require "../support/tui_contract"

private class ExitCommitProbe
  property? saved = true
  getter calls = 0

  def commit : Bool
    @calls += 1
    @saved
  end

  def save_all : Bool
    commit
  end

  def commit_on_exit : Bool
    commit
  end
end

private class SaveExitHarness
  include Gori::Tui::ExitGuard

  getter outcome = :running
  getter? quit_armed = true
  getter? stopped = false
  getter errors = [] of String
  property discard : Proc(Nil)?
  getter project_controller : ExitCommitProbe | Gori::Tui::ProjectController
  {% for name in %w[notes repeater fuzzer miner sequencer issues decoder rewriter] %}
    getter {{ name.id }}_controller = ExitCommitProbe.new
  {% end %}

  def initialize(@project_controller = ExitCommitProbe.new)
  end

  def exit_to(outcome : Symbol) : Nil
    finish_exit(outcome)
  end

  private def stop_all_jobs : Nil
    @stopped = true
  end

  def confirm(title : String, message : String, *, confirm_label : String, danger : Bool, &action : -> Nil) : Nil
    @discard = action
  end

  def status(message : String, kind : Symbol) : Nil
    @errors << message if kind == :error
  end
end

describe Gori::Tui::ExitGuard do
  it "keeps the project open with changed inline overrides, env variables and prefix" do
    TuiContract.with_session("project-draft-exit") do |session|
      project = Gori::Tui::ProjectController.new(TuiContract::Host.new(session))
      project.on_enter
      view = project.view

      view.focus_pane(:overrides)
      project.hostov_add_entry
      view.ov_field.not_nil!.insert('1')
      shell = SaveExitHarness.new(project)
      shell.exit_to(:quit)
      shell.outcome.should eq(:running)
      shell.discard.should_not be_nil
      view.ov_field.not_nil!.value.should eq("1")
      view.cancel_ov_add

      view.focus_pane(:env)
      project.env_add_var
      view.env_field.not_nil!.insert('K')
      shell = SaveExitHarness.new(project)
      shell.exit_to(:back)
      shell.outcome.should eq(:running)
      view.env_field.not_nil!.value.should eq("K")
      view.cancel_env_add

      prefix = Gori::Settings.env_prefix
      view.env_prefix_edit_start
      view.env_field.not_nil!.insert('!')
      shell = SaveExitHarness.new(project)
      shell.exit_to(:quit)
      shell.outcome.should eq(:running)
      view.env_field.not_nil!.value.should eq("#{prefix}!")
      Gori::Settings.env_prefix.should eq(prefix)
    end
  end

  it "allows exit when an inline editor contains only its original value" do
    TuiContract.with_session("project-clean-exit") do |session|
      project = Gori::Tui::ProjectController.new(TuiContract::Host.new(session))
      project.on_enter
      project.view.focus_pane(:env)
      project.view.env_prefix_edit_start
      shell = SaveExitHarness.new(project)
      shell.exit_to(:back)
      shell.outcome.should eq(:back)
      shell.discard.should be_nil
    end
  end

  it "keeps both exit paths open on a failed save, then exits after retry succeeds" do
    [:quit, :back].each do |outcome|
      shell = SaveExitHarness.new
      shell.notes_controller.saved = false
      shell.exit_to(outcome)
      shell.outcome.should eq(:running)
      shell.stopped?.should be_false
      shell.quit_armed?.should be_false
      shell.errors.last.should contain("Notes")
      shell.rewriter_controller.calls.should eq(1)
      shell.notes_controller.saved = true
      shell.exit_to(outcome)
      shell.outcome.should eq(outcome)
    end
  end

  it "reports every failed editor and still tries all saves" do
    shell = SaveExitHarness.new
    shell.notes_controller.saved = false
    shell.decoder_controller.saved = false
    shell.exit_to(:quit)
    shell.outcome.should eq(:running)
    shell.errors.last.should contain("Notes, Decoder")
    shell.rewriter_controller.calls.should eq(1)
  end

  it "allows either exit when all saves succeed" do
    [:quit, :back].each do |outcome|
      shell = SaveExitHarness.new
      shell.exit_to(outcome)
      shell.outcome.should eq(outcome)
      shell.errors.should be_empty
    end
  end
end

describe "explicit discard after a refused exit" do
  it "stops jobs and exits only when the operator accepts discarding the failed buffers" do
    [:quit, :back].each do |outcome|
      shell = SaveExitHarness.new
      shell.notes_controller.saved = false
      shell.exit_to(outcome)
      shell.outcome.should eq(:running)
      shell.stopped?.should be_false
      shell.discard.not_nil!.call
      shell.outcome.should eq(outcome)
      shell.stopped?.should be_true
    end
  end
end
