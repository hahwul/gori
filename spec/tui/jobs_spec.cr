require "../support/settings"
require "../../src/gori/tui/tty_out"
require "../../src/gori/tui/notifications"

include Gori::Tui

describe Gori::Tui::Jobs do
  it "tracks an active job and labels the activity chip" do
    jobs = Jobs.new
    id = jobs.start(:miner, "GET /api")
    jobs.any_active?.should be_true
    jobs.active.size.should eq(1)
    jobs.activity_label.should eq("mining 1")

    jobs.progress(id, 10, 100, "2 found")
    jobs.active.first.note.should eq("2 found")

    jobs.finish(id, :done, "3 found")
    jobs.any_active?.should be_false
    jobs.activity_label.should be_nil
  end

  it "collapses mixed kinds to a generic jobs:N label" do
    jobs = Jobs.new
    jobs.start(:miner, "a")
    jobs.start(:scan, "b")
    jobs.activity_label.should eq("jobs:2")
  end
end

describe "a paused job" do
  it "is live but not working, and the chip says so" do
    # A paused crawl read `discovering 1` with the spinner turning on every tab but its own.
    jobs = Jobs.new
    id = jobs.start(:discover, "http://t.test/")
    jobs.pause(id, true)
    jobs.any_active?.should be_true # an exit prompt still has to count it
    jobs.any_working?.should be_false
    jobs.activity_label.should eq("discovering 1 paused")

    jobs.pause(id, false)
    jobs.any_working?.should be_true
    jobs.activity_label.should eq("discovering 1")
  end

  it "is named apart from the working jobs, so the label still accounts for every live one" do
    # The statusline publishes `running` (every live job) beside this label.
    jobs = Jobs.new
    jobs.pause(jobs.start(:discover, "a"), true)
    jobs.start(:fuzz, "b")
    jobs.any_working?.should be_true
    jobs.active.size.should eq(2)
    jobs.activity_label.should eq("fuzzing 1 +1 paused")
  end
end

describe Gori::Tui::Notifications do
  it "pushes notes, counts unread, and marks them read" do
    n = Notifications.new
    n.empty?.should be_true
    n.push(:success, "Miner: 3 params found", Jobs::Goto.new(:miner, 7_i64))
    n.push(:error, "Miner: failed")
    n.unread.should eq(2)
    # newest-first
    n.all.first.message.should eq("Miner: failed")
    n.all.last.message.should eq("Miner: 3 params found")
    n.all.last.goto.try(&.session_id).should eq(7_i64)

    n.mark_all_read
    n.unread.should eq(0)
    n.clear
    n.empty?.should be_true
  end

  it "carries an optional detail, defaulting to nil" do
    # The long form an agent's reply brings with it (#1090). It is a TRAILING keyword with a
    # default because every other producer pushes a summary and nothing else — a note with no
    # detail is what the ring row jumps from, one with a detail is what it opens.
    n = Notifications.new
    n.push(:info, "Miner: 3 params found").detail.should be_nil
    note = n.push(:warn, "claude-code: the login flow still 302s",
      nil, source: "agent", detail: "Retried with the captured jar.\nSet-Cookie never arrives.")
    note.detail.should eq("Retried with the captured jar.\nSet-Cookie never arrives.")
    n.all.first.detail.should eq(note.detail) # …and it survives into the ring, not just the return
  end

  it "rings the buffer at the cap" do
    n = Notifications.new
    (Notifications::CAP + 10).times { |i| n.push(:info, "m#{i}") }
    n.all.size.should eq(Notifications::CAP)
    # the oldest were dropped; the newest survives at the front
    n.all.first.message.should eq("m#{Notifications::CAP + 9}")
  end
end

describe "Jobs overview" do
  it "keeps live work first and orders each group by recency" do
    jobs = Jobs.new
    live = jobs.start(:import, "old")
    jobs.finish(jobs.start(:import, "complete"), :done, "done")
    jobs.finish(jobs.start(:import, "cancelled"), :stopped, "cancelled")
    jobs.overview.map(&.state).should eq([:running, :stopped, :done])
    jobs.overview.first.id.should eq(live)
  end
end

describe Gori::Tui::Jobs do
  it "counts only working kinds until the last worker is paused" do
    jobs = Jobs.new
    jobs.pause(jobs.start(:scan, "first"), true)
    a = jobs.start(:other, "second")
    b = jobs.start(:other, "third")
    jobs.activity_label.should eq("jobs 2 +1 paused")
    jobs.pause(a, true)
    jobs.pause(b, true)
    jobs.activity_label.should eq("jobs:3 paused")
    jobs.finish(a, :done)
    jobs.finish(b, :done)
    jobs.activity_label.should eq("scanning 1 paused")
  end
end

describe Gori::Tui::Jobs do
  it "prunes the oldest finished jobs after a burst without dropping live jobs" do
    jobs = Jobs.new
    ids = Array.new(Jobs::CAP + 10) { jobs.start(:other, "item") }
    finished = ids.select(&.even?)
    finished.each { |id| jobs.finish(id, :done) }
    latest = jobs.start(:other, "new")
    jobs.active.map(&.id).should eq(ids.select(&.odd?) + [latest])
    jobs.overview.reject(&.running?).map(&.id).should eq(finished[11..].reverse)
    jobs.overview.size.should eq(Jobs::CAP)
  end
end

describe Gori::Tui::Jobs do
  it "returns a detached overview in live-first order across state changes" do
    jobs = Jobs.new
    ids = Array.new(5) { |i| jobs.start(:book, "document #{i}") }
    jobs.finish(ids[1], :done)
    jobs.finish(ids[3], :error)
    jobs.pause(ids[2], true)
    first = jobs.overview
    first.map(&.id).should eq([5, 3, 1, 4, 2])
    first.clear
    jobs.size.should eq(5)
    jobs.finish(ids[2], :stopped)
    jobs.overview.map(&.id).should eq([5, 1, 4, 3, 2])
  end

  it "formats a status with and without progress and ignores a stale pause on completion" do
    j = Jobs::Job.new(42, :book, "read")
    j.status_line.should eq("running · book #42")
    j.total = 24
    j.status_line.should eq("running · book #42")
    j.sent = 0
    j.paused = true
    j.status_line.should eq("paused 0/24 · book #42")
    j.total = nil
    j.state = :done
    j.status_line.should eq("done 0 · book #42")
  end
end

describe Gori::Tui::Jobs do
  it "counts paused work in first live order and folds only a fourth distinct kind" do
    jobs = Jobs.new
    jobs.finish(jobs.start(:scan, "old"), :done)
    first = jobs.start(:book, "one")
    second = jobs.start(:copy, "two")
    jobs.pause(first, true)
    jobs.start(:book, "three")
    jobs.start(:import, "four")
    jobs.active_summary.should eq("jobs 2 · jobs 1 · importing 1")
    jobs.start(:scan, "five")
    jobs.start(:scan, "six")
    jobs.active_summary.should eq("jobs 2 · jobs 1 · +2 more")
    jobs.finish(second, :stopped)
    jobs.active_summary.should eq("jobs 2 · importing 1 · scanning 2")
    jobs.active.each { |job| jobs.finish(job.id, :done) }
    jobs.active_summary.should be_nil
  end
end

describe Gori::Tui::Jobs do
  it "increments the first and last kinds across long runs of repeated jobs" do
    jobs = Jobs.new
    60.times do |index|
      id = jobs.start(index.even? ? :book : :import, "item")
      jobs.pause(id, true) if index % 3 == 0
    end
    jobs.active_summary.should eq("jobs 30 · importing 30")
    jobs.finish(1, :done)
    jobs.active_summary.should eq("importing 30 · jobs 29")
  end
end
