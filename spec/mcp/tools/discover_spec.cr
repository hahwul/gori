require "../../spec_helper"

module Gori::MCP
  class Tools
    def discover_timeout_plan_for_spec(h, ob : Gori::Outbound) : Gori::Discover::Plan
      build_discover_plan(h, ob)
    end

    def discover_drain_for_spec(djob : DiscoverJob, events : Array(Gori::Discover::Event)) : Nil
      @discover_jobs[djob.id] = djob
      events.each { |ev| drain_discover_event(djob, ev, 0_i64) }
    end
  end
end

private def discover_plan_timeout(store, timeout_arg : String) : Time::Span?
  args = %({"url":"http://127.0.0.1:9/","bruteforce":false#{timeout_arg}})
  tools_for(store).discover_timeout_plan_for_spec(JSON.parse(args), ungated_outbound).config.timeout
end

# discover_start read `timeout_ms` through a private reader with no ceiling, while every other
# MCP tool reads it through `fuzz_timeout` (1..600000 ms). Discover's stop only sets a flag, so
# an agent-chosen 1e19 left a stopped job `running` on a silent origin indefinitely. The plan
# is built only, nothing is sent.
describe "MCP discover_start timeout_ms" do
  [%("timeout_ms":1e19), %("timeout_ms":"99999999999999999999"),
   %("timeout_ms":9223372036854775807), %("timeout_ms":600001)].each do |arg|
    it "clamps #{arg} to the 600 s MCP ceiling on the plan the engine gets" do
      with_store { |store| discover_plan_timeout(store, ", #{arg}").should eq(10.minutes) }
    end
  end

  it "keeps the semantics below the ceiling" do
    with_store do |store|
      discover_plan_timeout(store, %(, "timeout_ms":2000)).should eq(2.seconds)
      discover_plan_timeout(store, %(, "timeout_ms":0)).should be_nil
      discover_plan_timeout(store, %(, "timeout_ms":-5)).should be_nil
      discover_plan_timeout(store, "").should be_nil
    end
  end
end

# A finished job built by hand: the events a run would emit, drained through the job's own
# handler, then read back through discover_status / discover_results. No origin, no engine run.
private def drained_job(tools, id : String, events : Array(Gori::Discover::Event)) : Nil
  engine = Gori::Discover::Engine.new("http://t/", [] of String,
    Gori::Discover::Sender.new(verify: false), Gori::Discover::Config.new)
  audit = Gori::MCP::Tools::JobAudit.new("http://t/", nil, 1, nil, 0_i64)
  tools.discover_drain_for_spec(Gori::MCP::Tools::DiscoverJob.new(id, engine, audit, nil), events)
end

private def discover_done(errors = 0_i64, **stats) : Gori::Discover::DoneEvent
  progress = Gori::Discover::Progress.new(100_i64, nil, 1, errors, 0, Gori::Discover::Phase.values.first)
  Gori::Discover::DoneEvent.new(progress,
    Gori::Discover::RunStats.new(100_i64, 1, 5, 0, 0, 0, 0, [0, 0, 0, 1], **stats), false)
end

private def discover_read(tools, tool : String, id : String) : JSON::Any
  JSON.parse(tools.call(tool, JSON.parse(%({"job_id":#{id.to_json}}))).text)
end

describe "MCP discover_status — what the run chose not to cover" do
  it "counts the id-shaped directories it did not sweep" do
    with_store do |store|
      tools = tools_for(store)
      drained_job(tools, "d-tdirs", [discover_done(template_dirs_skipped: 3)] of Gori::Discover::Event)
      discover_read(tools, "discover_status", "d-tdirs")["template_dirs_skipped"]?.should eq(3)
    end
  end
end
