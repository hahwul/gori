require "../../spec_helper"

# `cmd_repeater_minimize` prints and exits, so its output split is pinned on the source: on a
# live terminal the minimized wire (the target's bytes) and the removed-item labels are badged,
# and only a pipe gets the exact bytes — the split `gori run decoder` draws.
private def minimize_code : String
  File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "repeater_minimize.cr"))
    .lines.reject(&.lstrip.starts_with?('#')).join('\n')
end

describe "gori run repeater minimize text output" do
  it "badges the wire and the labels on a terminal and keeps the bytes for a pipe" do
    code = minimize_code
    code.should_not contain("write_value(STDOUT, wire, STDOUT.tty?)")
    code.should contain("term_safe_multiline(String.new(wire))")
    code.should contain("term_line(r.label)")
  end

  # `Report#applicable?` is where a run whose probes sent a `$BIND` as text says no (see
  # spec/repeater/minimize_spec.cr); --apply must ask it, and exit non-zero when it does.
  it "asks the report before --apply writes, and fails when the report says no" do
    code = minimize_code
    code.should contain("wanted_apply = apply && !interrupted_run && report.applicable?")
    code.should contain("exit 1 if report.aborted || withheld ||")
  end

  # The search sends for seconds from the row it read at the start: an edit saved meanwhile was
  # written over by a request trimmed from text the session no longer holds.
  it "writes only over the request it started from, and says what happened otherwise" do
    minimize_code.should contain("expected: rec)")
    with_store do |store|
      id = store.insert_repeater(target: "http://a.test", request: "GET /1 HTTP/1.1\r\n\r\n".to_slice,
        http2: false, auto_cl: true, flow_id: nil, position: 0)
      rec = store.get_repeater(id).not_nil!
      Gori::CLI::Run.minimize_not_applied(store, rec).should contain("still holds the original request")
      store.update_repeater(id, rec.target, "GET /2 HTTP/1.1\r\n\r\n".to_slice, false, true)
      store.update_repeater(id, rec.target, "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, expected: rec).should be_false
      Gori::CLI::Run.minimize_not_applied(store, rec).should contain("was edited during the search")
      store.delete_repeater(id)
      Gori::CLI::Run.minimize_not_applied(store, rec).should contain("was deleted during the search")
    end
  end
end
