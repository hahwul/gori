require "../spec_helper"
require "../support/memory_backend"
require "../../src/gori/tui/authorize_view"

include Gori::Tui

private def flow(method = "GET", target = "/admin", host = "h.test") : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", method, host, 443, target,
    200, 100_i64, Gori::Store::FlowState::Complete, 50_i64, 1_i64, "text/plain")
  head = "#{method} #{target} HTTP/1.1\r\nHost: #{host}\r\nCookie: s=1\r\n\r\n".to_slice
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", head, nil, nil, nil)
end

private def trial(name : String, baseline : Bool, status : Int32,
                  verdict : Gori::Authorize::Verdict) : Gori::Authorize::Trial
  meta = Gori::Repeater::ExchangeMeta.of(status, 40_i64, 1_000_i64, nil)
  summary = Gori::Authorize::ResponseSummary.new(status, 40_i64, 0_u64)
  resp = "HTTP/1.1 #{status} OK\r\n\r\n".to_slice
  Gori::Authorize::Trial.new(name, baseline, meta, verdict, baseline ? nil : "Δ size same",
    summary, "req".to_slice, resp, "body".to_slice)
end

private def target(bypass : Bool) : Gori::Authorize::Target
  other = bypass ? Gori::Authorize::Verdict::Same : Gori::Authorize::Verdict::Different
  Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/admin", [
    trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline),
    trial("anonymous", false, bypass ? 200 : 403, other),
  ])
end

# A request whose every non-baseline send failed: the trials exist, none of them compared
# anything, and `same_count` is zero exactly as it is for an endpoint that held.
private def unanswered_target : Gori::Authorize::Target
  meta = Gori::Repeater::ExchangeMeta.of(nil, nil, 0_i64, "connection refused")
  summary = Gori::Authorize::ResponseSummary.new(nil, nil, 0_u64, error: "connection refused")
  failed = Gori::Authorize::Trial.new("anonymous", false, meta, Gori::Authorize::Verdict::Error,
    nil, summary, "req".to_slice, nil, nil)
  Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/admin", [
    trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline),
    failed,
  ])
end

private def render(v : AuthorizeView, w = 120, h = 30) : Nil
  v.render(Screen.new(MemoryBackend.new(w, h)), Rect.new(0, 0, w, h), true)
end

# The same render, handing back the backend so a column can be read off the grid.
private def render_to(v : AuthorizeView, w = 120, h = 30) : MemoryBackend
  be = MemoryBackend.new(w, h)
  v.render(Screen.new(be), Rect.new(0, 0, w, h), true)
  be
end

# Where a row's VERDICT column starts, by finding the header's own.
private def verdict_col(be : MemoryBackend, header_row : Int32) : Int32
  be.row(header_row).index("VERDICT").not_nil!
end

describe AuthorizeView do
  # What quitting would lose: an endpoint that held is no finding, and nor is an unanswered one.
  it "counts the requests a run flagged" do
    v = AuthorizeView.new
    ids = %w[/a /b /c /d].map { |path| v.add(flow("GET", path)) }
    v.flagged_count.should eq(0)
    v.apply_result(ids[0], target(true))
    v.apply_result(ids[1], target(false))
    v.apply_result(ids[2], unanswered_target)
    v.apply_result(ids[3], Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/d", [
      trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline),
      trial("anonymous", false, 200, Gori::Authorize::Verdict::Review),
    ]))
    v.flagged_count.should eq(2)
  end

  # A run re-labels every row, so a `/` lens on the verdict word reshuffles the visible list
  # with no keypress. The cursor follows the request, not the row number — a later `d` acts on
  # what is under it.
  it "keeps the cursor on its request while a run reshuffles a verdict-word filter" do
    v = AuthorizeView.new
    ids = %w[/a /b /c /d].map { |p| v.add(flow(target: p)) }
    ids.each { |id| v.apply_result(id, target(false)) }
    v.filter.start
    "enforced".each_char { |c| v.handle_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
    v.move_row(-1) # `add` left the cursor on /d
    v.selected_entry.not_nil!.detail.row.target.should eq("/c")
    v.mark_running(ids.to_set)
    [ids[3], ids[0], ids[2]].each { |id| v.apply_result(id, target(false)) } # /b still running
    v.selected_entry.not_nil!.detail.row.target.should eq("/c")
  end

  # A master row and its detail pane must not contradict each other — the rule `settle_running`
  # states. The detail pane draws a trials table whenever a target is there, so a state that
  # means "no result" has to drop the one the run before it left.
  describe "a row that stops having a result" do
    it "drops the previous trials when a run declines it" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(false))
      v.apply_skip(id, :no_effect)
      e = v.entries.first
      e.state.should eq(:skipped)
      e.target.should be_nil
      v.pending_entries.size.should eq(1) # ^R can still ask again
      be = render_to(v)
      (0...30).any? { |y| be.row(y).includes?("IDENTITY") }.should be_false
      be.contains?("no identity changes them").should be_true
    end

    it "drops them when a re-run raises" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(true))
      v.apply_error(id, "connection refused")
      v.entries.first.target.should be_nil
      be = render_to(v)
      (0...30).any? { |y| be.row(y).includes?("IDENTITY") }.should be_false
      be.contains?("connection refused").should be_true
    end
  end

  # Every column here is placed by MEASURING the text before it, and a Hangul or CJK glyph is
  # one character and TWO display columns. Measured in characters, a name or a path of them
  # pushed VERDICT off its column and over the text to its left.
  describe "columns of wide characters" do
    it "keeps the request row's verdict on the header's column" do
      v = AuthorizeView.new
      v.add(flow("GET", "/관리자/설정/사용자목록", "테스트.example"))
      be = render_to(v)
      # row 0 = the "N requests · identities:" line, 1 = the column header, 2 = the request.
      be.row(2).index("pending").should eq(verdict_col(be, 1))
    end

    it "keeps the trial table's verdict on its header's column" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/admin", [
        trial("관리자세션", true, 200, Gori::Authorize::Verdict::Baseline),
        trial("익명", false, 403, Gori::Authorize::Verdict::Different),
      ]))
      be = render_to(v)
      hdr = (0...30).find { |y| be.row(y).includes?("IDENTITY") }.not_nil!
      col = verdict_col(be, hdr)
      be.row(hdr + 1).index("baseline").should eq(col)
      be.row(hdr + 2).index("different").should eq(col)
    end
  end

  # HOST / PATH and Δ VS BASELINE were fixed at 38 and 22 columns, drawn with no width, so a
  # narrow card ran the row over its own border and never drew VERDICT, while a wide one still
  # cut every delta to its status half (#1433). The elastic column gives way to VERDICT now.
  describe "column widths" do
    it "keeps the request row's verdict inside a narrow card" do
      v = AuthorizeView.new
      v.add(flow("GET", "/api/v2/organisations/acme/projects/42/members/settings", "tenant.example.test"))
      be = render_to(v, 56, 30)
      be.row(2).index("pending").should eq(verdict_col(be, 1))
    end

    it "keeps the trial table's verdict inside a narrow card" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(false))
      be = render_to(v, 56, 30)
      hdr = (0...30).find { |y| be.row(y).includes?("IDENTITY") }.not_nil!
      be.row(hdr + 2).index("different").should eq(verdict_col(be, hdr))
    end

    it "draws a whole delta when the card has the room" do
      v = AuthorizeView.new
      id = v.add(flow)
      delta = "Δ status 200 → 403 · size +1.2 KB · time +35 ms"
      meta = Gori::Repeater::ExchangeMeta.of(403, 40_i64, 1_000_i64, nil)
      v.apply_result(id, Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/admin", [
        trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline),
        Gori::Authorize::Trial.new("anonymous", false, meta, Gori::Authorize::Verdict::Different, delta,
          Gori::Authorize::ResponseSummary.new(403, 40_i64, 0_u64), "req".to_slice,
          "HTTP/1.1 403 Forbidden\r\n\r\n".to_slice, "body".to_slice),
      ]))
      be = render_to(v, 140, 30)
      be.contains?(delta).should be_true
    end
  end

  it "starts empty with the two built-in identities and renders the empty state" do
    v = AuthorizeView.new
    v.any_requests?.should be_false
    v.identities.size.should eq(2)
    v.identities.first.baseline?.should be_true
    v.identities.last.name.should eq("anonymous")
    render(v)
  end

  it "loads MANY requests, one entry each, selecting the newest" do
    v = AuthorizeView.new
    id1 = v.add(flow("GET", "/a"))
    id2 = v.add(flow("POST", "/b"))
    v.size.should eq(2)
    id1.should_not eq(id2)
    v.selected_entry.not_nil!.method.should eq("POST") # newest selected
    v.label.should contain("2 req")
    render(v)
  end

  it "applies per-request results by entry id and reports an aggregate verdict" do
    v = AuthorizeView.new
    a = v.add(flow("GET", "/admin"))
    b = v.add(flow("GET", "/public"))
    v.apply_result(a, target(bypass: true))
    v.apply_result(b, target(bypass: false))
    v.entry_by_id(a).not_nil!.verdict.should eq(:bypass)
    v.entry_by_id(b).not_nil!.verdict.should eq(:enforced)
    v.bypasses_in(v.entries.map(&.id).to_set).should eq(1)
    render(v)
  end

  # `review` is the word for "there is something here to judge"; a request nothing answered
  # has nothing. It used to land there because the row only asked "did any match?" and "did
  # all differ?" — both false when every send errored.
  it "reports a request whose every send failed as error, not review" do
    v = AuthorizeView.new
    a = v.add(flow("GET", "/admin"))
    v.apply_result(a, unanswered_target)
    v.entry_by_id(a).not_nil!.state.should eq(:done)
    v.entry_by_id(a).not_nil!.verdict.should eq(:error)
    v.unanswered_in(Set{a}).should eq(1)
    v.unanswered_reason_in(Set{a}).should eq("connection refused")
    v.baseline_only_answered_in(Set{a}).should eq(1) # its baseline answered 200
    # …and it is not counted as a finding either way.
    v.bypasses_in(v.entries.map(&.id).to_set).should eq(0)
    render(v)
  end

  it "does not call a request unanswered while one identity still replied" do
    v = AuthorizeView.new
    a = v.add(flow("GET", "/admin"))
    v.apply_result(a, target(bypass: false))
    v.unanswered_in(Set{a}).should eq(0)
    v.unanswered_reason_in(Set{a}).should be_nil
  end

  it "marks queued entries running and clears the flag on result" do
    v = AuthorizeView.new
    a = v.add(flow)
    v.mark_running(Set{a})
    v.entry_by_id(a).not_nil!.state.should eq(:running)
    v.entry_by_id(a).not_nil!.verdict.should eq(:running)
    v.apply_result(a, target(bypass: false))
    v.entry_by_id(a).not_nil!.state.should eq(:done)
  end

  it "moves the request cursor and the identity sub-cursor independently" do
    v = AuthorizeView.new
    a = v.add(flow("GET", "/a"))
    v.add(flow("GET", "/b"))
    v.apply_result(a, target(bypass: true))
    v.move_row(-1) # back to the first request
    v.selected_entry.not_nil!.method.should eq("GET")
    v.move_trial(1) # onto the anonymous identity
    v.selected_trial.not_nil!.identity.should eq("anonymous")
    render(v)
  end

  it "clears back to the empty state" do
    v = AuthorizeView.new
    v.add(flow)
    v.clear
    v.any_requests?.should be_false
    v.selected_entry.should be_nil
  end

  # An entry id is what a finished run's outcome carries back. `clear`/`remove` must never let
  # one be reused, or an outcome still in flight from the previous batch lands on a new row.
  it "never recycles an entry id, not even after clear" do
    v = AuthorizeView.new
    first = v.add(flow)
    v.clear
    v.add(flow).should be > first
  end

  describe "run-mode batches" do
    it "counts an entry with no result as pending, including one whose send errored" do
      v = AuthorizeView.new
      never = v.add(flow("GET", "/never"))
      errored = v.add(flow("GET", "/errored"))
      finished = v.add(flow("GET", "/done"))
      v.apply_error(errored, "connection refused")
      v.apply_result(finished, target(bypass: false))

      pending = v.pending_entries.map(&.id)
      pending.should contain(never)
      pending.should contain(errored) # no verdict yet ⇒ unfinished work
      pending.should_not contain(finished)
      v.pending_count.should eq(2)
      v.completed_in(v.entries.map(&.id).to_set).should eq(1)
    end

    it "excludes an in-flight entry from both pending and runnable" do
      v = AuthorizeView.new
      a = v.add(flow("GET", "/a"))
      v.add(flow("GET", "/b"))
      v.mark_running(Set{a})
      v.pending_entries.map(&.id).should_not contain(a)
      v.runnable.map(&.id).should_not contain(a)
    end

    it "runnable keeps already-done entries (that is what Run all re-sends)" do
      v = AuthorizeView.new
      done = v.add(flow)
      v.apply_result(done, target(bypass: true))
      v.runnable.map(&.id).should contain(done)
      v.pending_entries.map(&.id).should_not contain(done)
    end
  end

  describe "stop settling" do
    it "restores a stopped row to done when it already held a result" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(bypass: true)) # a previous run
      v.mark_running(Set{id})                  # Run all picked it up again
      v.settle_running(Set{id})
      # NOT :pending — the master row would read "pending" while the detail pane still drew
      # the old trials table.
      v.entry_by_id(id).not_nil!.state.should eq(:done)
    end

    it "restores a stopped row that never ran to pending" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.mark_running(Set{id})
      v.settle_running(Set{id})
      v.entry_by_id(id).not_nil!.state.should eq(:pending)
    end

    it "restores a stopped row whose previous send errored to error" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_error(id, "connection refused")
      v.mark_running(Set{id})
      v.settle_running(Set{id})
      v.entry_by_id(id).not_nil!.state.should eq(:error)
    end

    it "leaves rows outside the batch alone" do
      v = AuthorizeView.new
      mine = v.add(flow("GET", "/a"))
      other = v.add(flow("GET", "/b"))
      v.mark_running(Set{mine, other})
      v.settle_running(Set{mine})
      v.entry_by_id(other).not_nil!.state.should eq(:running)
    end

    it "tracks the stop flag and resets it on demand" do
      v = AuthorizeView.new
      v.stop_requested?.should be_false
      v.request_stop
      v.stop_requested?.should be_true
      v.reset_stop
      v.stop_requested?.should be_false
    end
  end

  # A run summary describes THAT run. Counting queue-wide credited a three-request batch with
  # every result the queue happened to hold ("ran 6"), which a live run showed plainly.
  describe "batch-scoped counts" do
    it "counts only the batch's completed entries and bypasses" do
      v = AuthorizeView.new
      old = v.add(flow("GET", "/old"))
      fresh = v.add(flow("GET", "/fresh"))
      v.apply_result(old, target(bypass: true))   # an earlier run
      v.apply_result(fresh, target(bypass: true)) # this run

      batch = Set{fresh}
      v.completed_in(batch).should eq(1)
      v.bypasses_in(batch).should eq(1)
      # the queue-wide totals still see both
      v.completed_in(v.entries.map(&.id).to_set).should eq(2)
      v.bypasses_in(v.entries.map(&.id).to_set).should eq(2)
    end

    it "counts nothing for a batch whose entries never produced a result" do
      v = AuthorizeView.new
      a = v.add(flow)
      v.completed_in(Set{a}).should eq(0)
      v.bypasses_in(Set{a}).should eq(0)
    end
  end

  # Changing the identity set invalidates every result already on screen: those verdicts were
  # produced under the OLD set. Without this, an operator who fixes a session cookie and
  # presses ^R is told "every request already has a result" and nothing goes out.
  describe "identity revisions" do
    it "makes a finished entry pending again when the identities change" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(bypass: false))
      v.pending_entries.should be_empty

      v.identities = [Gori::Authorize::Identity.new("new-session", set_headers: [{"Cookie", "x"}])]
      v.pending_entries.map(&.id).should eq([id])
      v.pending_count.should eq(1)
    end

    it "keeps the old verdict on screen while it waits to be re-run" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(bypass: true))
      v.identities = [Gori::Authorize::Identity.new("other")]
      # still readable — it is what those identities saw, just no longer current
      v.entry_by_id(id).not_nil!.verdict.should eq(:bypass)
      render(v)
    end

    it "does not bump the revision when the set is assigned an equal list" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(bypass: false))
      v.identities = AuthorizeView.default_identities # same content
      v.pending_entries.should be_empty
    end

    it "counts a re-run under the new set as current again" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(bypass: false))
      v.identities = [Gori::Authorize::Identity.new("other")]
      v.apply_result(id, target(bypass: false))
      v.pending_entries.should be_empty
    end
  end

  # Passive replay can be on and yet do nothing — most often because the project has no
  # scope include rule. The status line that says so is transient and the operator is usually
  # in a browser, so the tab itself has to carry the answer.
  describe "the passive note" do
    it "replaces the empty state's headline while passive is on" do
      v = AuthorizeView.new
      b = MemoryBackend.new(100, 30)
      v.render(Screen.new(b), Rect.new(0, 0, 100, 30), true)
      b.contains?("no requests queued").should be_true

      v.passive_note = "passive replay on — add a scope include rule to replay anything"
      b2 = MemoryBackend.new(100, 30)
      v.render(Screen.new(b2), Rect.new(0, 0, 100, 30), true)
      b2.contains?("add a scope include rule").should be_true
      b2.contains?("no requests queued").should be_false
    end

    it "goes back to the plain headline when passive is switched off" do
      v = AuthorizeView.new
      v.passive_note = "passive replay on — waiting for authenticated GETs"
      v.passive_note = nil
      b = MemoryBackend.new(100, 30)
      v.render(Screen.new(b), Rect.new(0, 0, 100, 30), true)
      b.contains?("no requests queued").should be_true
    end
  end

  # Review findings, each pinned where it broke.
  describe "re-run eligibility" do
    # A manual ^R is the operator asking again, and a request that raised is exactly what they
    # might want retried.
    it "still offers a raised entry to a manual run" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_error(id, "boom")
      v.pending_entries.map(&.id).should contain(id)
    end

    # ...but passive asks on every drain tick with nobody watching, so an entry that raises by
    # construction would be re-dispatched forever, one fiber and one Jobs row per tick.
    it "keeps a raised entry out of passive's unattended re-run" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_error(id, "boom")
      v.auto_pending_entries.map(&.id).should_not contain(id)
    end

    # The run took the host for down: nothing was sent. Passive would ask a dead host for ever.
    it "offers a request that was never sent to a manual run only" do
      v = AuthorizeView.new
      id = v.add(flow)
      summary = Gori::Authorize::ResponseSummary.new(nil, nil, 0_u64, error: Gori::Authorize::Patience::SILENT)
      none = [true, false].map do |base|
        Gori::Authorize::Trial.new("i", base, Gori::Repeater::ExchangeMeta.of(nil, nil, nil, summary.error),
          base ? Gori::Authorize::Verdict::Baseline : Gori::Authorize::Verdict::Error, nil, summary, Bytes.empty, nil, nil)
      end
      v.apply_result(id, Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/a", none))
      {v.pending_entries.map(&.id), v.pending_count, v.auto_pending_entries.size}.should eq({[id], 1, 0})
    end

    it "offers it to passive again once the identity set changes" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_error(id, "boom")
      v.identities = [Gori::Authorize::Identity.new("other", set_headers: [{"Cookie", "x"}])]
      v.auto_pending_entries.map(&.id).should contain(id)
    end

    it "offers a never-run entry to both" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.pending_entries.map(&.id).should contain(id)
      v.auto_pending_entries.map(&.id).should contain(id)
    end
  end

  # Sandbox or an EXCLUDE rule refuses every send before the socket. Reporting that as "no
  # identity matched the baseline" claims a result for traffic that never left.
  describe "gate refusals" do
    it "reports a request whose every send the gate refused" do
      v = AuthorizeView.new
      id = v.add(flow)
      errored = Gori::Repeater::ExchangeMeta.of(nil, nil, nil, "sandbox: blocked")
      summary = Gori::Authorize::ResponseSummary.new(nil, nil, 0_u64, error: "sandbox: blocked")
      trials = [
        Gori::Authorize::Trial.new("as-captured", true, errored, Gori::Authorize::Verdict::Baseline,
          nil, summary, "req".to_slice, nil, nil),
        Gori::Authorize::Trial.new("anon", false, errored, Gori::Authorize::Verdict::Error,
          nil, summary, "req".to_slice, nil, nil),
      ]
      v.apply_result(id, Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/a", trials,
        2_i64, "sandbox: blocked"))
      v.blocked_in(Set{id}).should eq(1)
      v.blocked_reason_in(Set{id}).should eq("sandbox: blocked")
    end

    it "does not call a normal run blocked" do
      v = AuthorizeView.new
      id = v.add(flow)
      v.apply_result(id, target(bypass: false))
      v.blocked_in(Set{id}).should eq(0)
      v.blocked_reason_in(Set{id}).should be_nil
    end
  end

  # `short_pane_clamp_spec` pins this for the EMPTY state; the populated view had no such
  # guard and drew a request row over the hint line on a 3-row body.
  it "never draws a request row below its pane, at any height the app supports" do
    (2..20).each do |h|
      v = AuthorizeView.new
      3.times { |i| v.add(flow("GET", "/r#{i}")) }
      margin = 6
      b = MemoryBackend.new(80, h + margin)
      v.render(Screen.new(b), Rect.new(0, 0, 80, h), true)
      (h...(h + margin)).each do |y|
        b.row(y).strip.should eq(""), "spilled onto row #{y} at 80x#{h}"
      end
    end
  end

  describe "queue editing" do
    it "removes the cursor entry and clamps the cursor" do
      v = AuthorizeView.new
      v.add(flow("GET", "/a"))
      b = v.add(flow("GET", "/b")) # cursor lands here
      v.remove_selected.should be_true
      v.size.should eq(1)
      v.entry_by_id(b).should be_nil
      v.selected_entry.not_nil!.host_path.should contain("/a")
    end

    it "refuses to remove a row that is mid-run" do
      v = AuthorizeView.new
      a = v.add(flow)
      v.mark_running(Set{a})
      v.remove_selected.should be_false
      v.size.should eq(1)
    end

    it "reports the queued flow ids for dedup" do
      v = AuthorizeView.new
      v.add(flow)
      v.queued_flow_ids.should eq(Set{1_i64})
    end
  end

  # Neither pane windowed, and both fill from the outside: `Send to Authorize` takes every
  # marked flow at once, passive replay queues up to 200 rows unattended, and an identity set
  # is as long as the operator makes it. Drawing from index 0 and breaking at the pane's edge
  # meant the cursor simply left the screen — ↑/↓ and ⇥ went on moving it, the panes below went
  # on following it, and nothing drawn said which row was selected or that more existed.
  describe "scrolling" do
    it "windows the request list onto the cursor" do
      v = AuthorizeView.new
      30.times { |i| v.add(flow("GET", "/p#{i}")) } # `add` selects the row it appends
      be = render_to(v)
      be.contains?("/p29").should be_true
      # …and the CURSOR mark is on it, not merely the text somewhere on screen: the detail pane
      # below prints the selected request's URL either way, which is exactly how this looked
      # like it was working.
      row = (0...30).find { |y| be.row(y).includes?("/p29") && be.row(y).starts_with?("▎") }
      row.should_not be_nil
    end

    it "scrolls back with the cursor" do
      v = AuthorizeView.new
      30.times { |i| v.add(flow("GET", "/p#{i}")) }
      render_to(v)
      v.move_row(-29)
      be = render_to(v)
      be.row(2).should contain("/p0")
      be.contains?("/p29").should be_false
    end

    # The trials table gets a BUDGET rather than the whole pane. With eight identities it took
    # every row and the response preview — the thing ⇥ exists to read — never drew at all, on
    # the configuration that has the most to compare.
    it "windows the identity table and still draws the response" do
      v = AuthorizeView.new
      e = v.add(flow)
      trials = [trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline)]
      8.times { |i| trials << trial("id#{i}", false, 403, Gori::Authorize::Verdict::Different) }
      v.apply_result(e, Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/admin", trials))
      8.times { v.move_trial(1) } # onto the last identity
      be = render_to(v, 120, 14)
      sub = (0...14).find { |y| be.row(y).includes?("id7") && be.row(y).starts_with?("▎") }
      sub.should_not be_nil
      be.contains?("HTTP/1.1 403").should be_true # the response preview survived
    end

    # ⇟ and the wheel do not know how long the response is or how tall the pane turned out to
    # be, so the offset ran past the end and the pane went blank with no ↓ left to press.
    it "clamps the response scroll to the last page" do
      v = AuthorizeView.new
      e = v.add(flow)
      v.apply_result(e, target(false))
      v.scroll_detail(500)
      render_to(v).contains?("HTTP/1.1 200").should be_true
    end

    # A sub-cursor outliving the trials it indexed: ⇧R re-runs a row whose identity set has
    # since lost a member, and `apply_skip` / `apply_error` drop the target outright. An index
    # past the end selected no trial, so nothing was highlighted and no response drew.
    it "clamps the sub-cursor when the trial list shrinks" do
      v = AuthorizeView.new
      e = v.add(flow)
      trials = [trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline)]
      4.times { |i| trials << trial("id#{i}", false, 403, Gori::Authorize::Verdict::Different) }
      v.apply_result(e, Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/admin", trials))
      4.times { v.move_trial(1) }
      v.apply_result(e, target(false)) # re-run under two identities
      render_to(v)
      v.selected_trial.not_nil!.identity.should eq("as-captured")
    end

    # `render_list` drew its column header before asking whether the pane had a row for it.
    it "draws nothing below a one-row pane" do
      v = AuthorizeView.new
      3.times { |i| v.add(flow("GET", "/q#{i}")) }
      be = MemoryBackend.new(80, 8)
      v.render(Screen.new(be), Rect.new(0, 0, 80, 1), true)
      (1...8).each { |y| be.row(y).strip.should eq("") }
    end
  end
end

# A Target with NO non-baseline trial at all: every row IS the baseline, so nothing was
# compared. Two identities both carrying `baseline:true` produced exactly this, and the three
# surfaces gave it three different words — `gori run authorize` `[x] error`, the tab `review`,
# MCP `enforced`. The split is exclusive (a request either compared something or it did not),
# so it is decided by the SUM of the comparisons, and `review` — "there is something here to
# judge" — is not the word for a row with nothing in it.
describe AuthorizeView do
  it "reports a request that compared nothing as error, not review" do
    v = AuthorizeView.new
    a = v.add(flow("GET", "/admin"))
    only_baseline = Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/admin", [
      trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline),
    ])
    only_baseline.uncompared?.should be_true
    v.apply_result(a, only_baseline)
    v.entry_by_id(a).not_nil!.verdict.should eq(:error)
    v.bypasses_in(v.entries.map(&.id).to_set).should eq(0)
    render(v)
  end
end

# The request list up top and the detail below are two mouse targets, hit-tested against
# the geometry the LAST frame drew (the `OastController#callback_row_at` rule: invert the
# window, never move it). The only list-bearing tab that took no click at all until now.
describe AuthorizeView, "mouse geometry" do
  it "maps a click to the visible row under it" do
    v = AuthorizeView.new
    v.add(flow("GET", "/one"))
    v.add(flow("GET", "/two"))
    v.add(flow("GET", "/three"))
    v.list_row_at(5, 2).should be_nil # nothing drawn yet — no frame, no rows
    render(v, 120, 30)
    # row 0 is the header line, row 1 the column header, rows from 2
    v.list_row_at(5, 2).should eq(0)
    v.list_row_at(5, 4).should eq(2)
    v.list_row_at(5, 5).should be_nil # past the three rows
    v.list_contains?(5, 3).should be_true
    v.list_row_at(5, 20).should be_nil
    v.select_row(2)
    v.selected_entry.not_nil!.host_path.should contain("/three")
  end

  it "maps a click below the list to the identity row under it" do
    v = AuthorizeView.new
    v.apply_result(v.add(flow), target(true))
    v.trial_at(5, 7).should be_nil # nothing drawn yet
    be = render_to(v)
    anonymous = (0...30).find! { |y| be.row(y).includes?("anonymous") && be.row(y).includes?("same") }
    v.trial_at(5, anonymous).should eq(1)
    v.trial_at(5, anonymous + 1).should be_nil
    v.select_trial(1)
    v.selected_trial.not_nil!.identity.should eq("anonymous")
  end

  it "forgets last frame's rows when a frame draws no list" do
    v = AuthorizeView.new
    v.add(flow("GET", "/one"))
    render(v, 120, 30)
    v.list_row_at(5, 2).should eq(0)
    v.clear
    render(v, 120, 30)
    v.list_row_at(5, 2).should be_nil
  end
end

describe "AuthorizeView object id rows" do
  object_test = ->(ids : Array({String, String})) do
    positions = Gori::Authorize::ObjectIds.positions("/orders/1042")
    Gori::Authorize::ObjectIds::Test.new(positions.last, ids)
  end
  object_target = ->(long : Bool) do
    a, b = long ? {"ORD-2026-0000001042", "ORD-2026-0000002077"} : {"1042", "2077"}
    Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/orders/1042", [
      trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline).copy_with(object: a),
      trial("bob", false, 200, Gori::Authorize::Verdict::Review).copy_with(object: a, note: "it answers the same without credentials"),
      trial("bob", true, 200, Gori::Authorize::Verdict::Baseline).copy_with(object: b),
      trial("as-captured", false, 200, Gori::Authorize::Verdict::Same).copy_with(object: b),
    ], object_position: "path 2")
  end

  it "sits beside the capture's own row and counts as neither it nor its duplicate" do
    v = AuthorizeView.new
    v.add(flow(target: "/orders/1042"), object_test.call([{"as-captured", "1042"}, {"bob", "2077"}]))
    v.selected_entry.not_nil!.host_path.should eq("h.test/orders/{2 ids}")
    v.queued_flow_ids.should be_empty
    v.pending_entries.size.should eq(1)
    v.auto_pending_entries.should be_empty
    v.add(flow(target: "/orders/1042"))
    v.queued_flow_ids.size.should eq(1)
    v.auto_pending_entries.size.should eq(1)
  end

  it "adds an ID column to its own result only, and opens on the finding" do
    v = AuthorizeView.new
    id = v.add(flow(target: "/orders/1042"), object_test.call([{"as-captured", "1042"}, {"bob", "2077"}]))
    v.apply_result(id, object_target.call(false))
    v.selected_trial.not_nil!.verdict.same?.should be_true
    be = render_to(v, 80, 24)
    grid = (0...24).map { |y| be.row(y) }
    head = grid.find!(&.includes?("IDENTITY"))
    head.should match(/IDENTITY\s+ID\s+STATUS/)
    head.should contain("VERDICT")
    grid.any?(&.matches?(/as-captured\s+2077\s+200.*⚠ same/)).should be_true
    grid.any?(&.includes?("h.test/orders/{2 ids}")).should be_true

    plain = v.add(flow)
    v.apply_result(plain, target(bypass: true))
    be = render_to(v, 80, 24)
    (0...24).map { |y| be.row(y) }.find!(&.includes?("IDENTITY")).should match(/IDENTITY\s+STATUS/)
  end

  it "says why a row is held at review, under the response it belongs to" do
    v = AuthorizeView.new
    id = v.add(flow(target: "/orders/1042"), object_test.call([{"as-captured", "1042"}, {"bob", "2077"}]))
    v.apply_result(id, object_target.call(false))
    v.move_trial(-2)
    be = render_to(v, 80, 24)
    (0...24).any? { |y| be.row(y).includes?("it answers the same without credentials") }.should be_true
  end

  it "opens on the reason when nothing leaked" do
    v = AuthorizeView.new
    id = v.add(flow(target: "/orders/1042"), object_test.call([{"as-captured", "1042"}, {"bob", "2077"}]))
    held = object_target.call(false)
    trials = held.trials.map { |t| t.verdict.same? ? t.copy_with(verdict: Gori::Authorize::Verdict::Review) : t }
    v.apply_result(id, Gori::Authorize::Target.new(1_i64, "GET", held.url, trials, object_position: "path 2"))
    v.selected_trial.not_nil!.note.should_not be_nil
    v.reviews_in(Set{id}).should eq(2)
  end

  it "cuts a long id in the middle, where ids of one shape agree" do
    v = AuthorizeView.new
    id = v.add(flow(target: "/orders/1042"), object_test.call([{"as-captured", "1042"}, {"bob", "2077"}]))
    v.apply_result(id, object_target.call(true))
    be = render_to(v, 80, 24)
    grid = (0...24).map { |y| be.row(y) }
    grid.any?(&.includes?("ORD-20…001042")).should be_true
    grid.any?(&.includes?("ORD-20…002077")).should be_true
  end

  it "drops the old result when its ids change" do
    v = AuthorizeView.new
    id = v.add(flow(target: "/orders/1042"), object_test.call([{"as-captured", "1042"}, {"bob", "2077"}]))
    v.apply_result(id, object_target.call(false))
    v.retest_object_ids(id, object_test.call([{"as-captured", "1042"}, {"bob", "2077"}, {"eve", "3"}])).should be_true
    e = v.selected_entry.not_nil!
    e.host_path.should eq("h.test/orders/{3 ids}")
    e.target.should be_nil
    e.state.should eq(:pending)
  end
end

describe "AuthorizeView with an identity that was never sent" do
  it "keeps the verdict and says how many identities it does not cover" do
    v = AuthorizeView.new
    id = v.add(flow)
    v.apply_result(id, Gori::Authorize::Target.new(1_i64, "GET", "https://h.test/admin", [
      trial("as-captured", true, 200, Gori::Authorize::Verdict::Baseline),
      trial("anonymous", false, 403, Gori::Authorize::Verdict::Different),
      trial("nokey", false, 200, Gori::Authorize::Verdict::NoEffect),
    ]))
    be = render_to(v, 80)
    (0...30).any? { |y| be.row(y).includes?("enforced · 1 not tested") }.should be_true
    v.apply_result(id, target(false))
    be = render_to(v, 80)
    (0...30).any? { |y| be.row(y).includes?("not tested") }.should be_false
  end
end
