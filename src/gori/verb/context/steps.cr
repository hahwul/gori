# The Steps tab: verbs, reopens Gori::Verb::ExecContext (see verb/context.cr).
abstract class Gori::Verb::ExecContext
  abstract def steps_selected : Nil      # History's selection becomes steps
  abstract def steps_from_repeater : Nil # the Repeater's marked sub-tabs become steps
  abstract def steps_new : Nil           # an empty scenario
  abstract def steps_rename_subtab : Nil
  abstract def steps_close_subtab : Nil # delete the scenario
  abstract def steps_run_all : Nil
  abstract def steps_run_variant : Nil # only the variant under the cursor
  abstract def steps_stop : Nil
  abstract def steps_add_step : Nil    # pick a Repeater sub-tab
  abstract def steps_add_variant : Nil # change the step under the cursor
  abstract def steps_move(delta : Int32) : Nil
  abstract def steps_delete : Nil  # the variant under the cursor, or the step
  abstract def steps_request : Nil # the step's request, in the Repeater
  abstract def steps_open : Nil    # the flow a cell recorded, in History
  abstract def steps_issue : Nil   # file the cell's difference with its retest
  abstract def steps_runs : Nil    # read one past run alone
  abstract def steps_copy : Nil
  abstract def steps_scenario? : Bool
  abstract def steps_running? : Bool
  abstract def steps_step? : Bool    # the cursor is on a step
  abstract def steps_variant? : Bool # the cursor is on a variant
  abstract def steps_flow? : Bool    # the cell under the cursor recorded a flow
  abstract def steps_differs? : Bool # the cell under the cursor differs from the normal run
  abstract def steps_has_runs? : Bool
  abstract def steps_detail_readable? : Bool # the detail has focus: the gate of its read verbs
end
