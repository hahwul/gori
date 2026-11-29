require "./spec_helper"

# A stand-in for the host: a process the example starts and kills. Killed AND reaped, because
# a zombie still answers `kill(pid, 0)`; a real host's parent reaps it, and `gone?` reads the
# reparenting for the case where nobody does (the example after this one).
private def with_helper_process(&)
  posix_only!("a `sleep` helper process")
  helper = Process.new("sleep", ["30"])
  begin
    yield helper
  ensure
    unless helper.terminated?
      helper.terminate(graceful: false) rescue nil
      helper.wait
    end
  end
end

private def kill_and_reap(helper : Process) : Nil
  helper.terminate(graceful: false)
  helper.wait
end

describe Gori::HostWatch do
  it "says a process is gone only once it has exited" do
    with_helper_process do |helper|
      Gori::HostWatch.gone?(helper.pid, own_parent: false).should be_false
      kill_and_reap(helper)
      Gori::HostWatch.gone?(helper.pid, own_parent: false).should be_true
    end
  end

  # The kernel reparents a dead parent's children at once, while `kill(pid, 0)` answers for the
  # parent until it is reaped: so for the capture's own parent, a changed ppid is gone too.
  it "reads a changed parent pid as the parent being gone, even while that pid still answers" do
    posix_only!("reparenting")
    Gori::HostWatch.own_parent?(Process.ppid).should be_true
    Gori::HostWatch.own_parent?(Process.pid).should be_false
    Gori::HostWatch.gone?(Process.ppid, own_parent: true).should be_false
    # This process is alive, but it is not our parent: claimed as one, it reads as gone.
    Gori::HostWatch.gone?(Process.pid, own_parent: true).should be_true
    Gori::HostWatch.gone?(Process.pid, own_parent: false).should be_false
  end

  it "keeps watching while the process lives and fires once, within an interval, when it exits" do
    with_helper_process do |helper|
      fired = Channel(Nil).new(4)
      stop = Gori::HostWatch.watch_parent(helper.pid, false, 20.milliseconds) { fired.send(nil) }
      begin
        select
        when fired.receive then fail "fired while the process was alive"
        when timeout(150.milliseconds)
        end
        kill_and_reap(helper)
        select
        when fired.receive
        when timeout(2.seconds) then fail "did not fire after the process exited"
        end
        select
        when fired.receive then fail "fired twice"
        when timeout(100.milliseconds)
        end
      ensure
        stop.close
      end
    end
  end

  it "stops polling once its channel is closed" do
    gone = false
    polls = 0
    fired = Channel(Nil).new(1)
    stop = Gori::HostWatch.watch_parent(1_i64, false, 10.milliseconds, -> { polls += 1; gone }) { fired.send(nil) }
    sleep 60.milliseconds
    stop.close
    sleep 30.milliseconds
    seen = polls
    gone = true
    sleep 60.milliseconds
    polls.should eq(seen)
    select
    when fired.receive then fail "fired after the watch was stopped"
    else
    end
  end

  it "fires when STDIN reaches end of file, and not while its writer holds it open" do
    reader, writer = IO.pipe
    fired = Channel(Nil).new(1)
    Gori::HostWatch.watch_stdin(reader) { fired.send(nil) }
    begin
      writer.puts "a host may write; the bytes are discarded"
      writer.flush
      select
      when fired.receive then fail "fired while the writer was open"
      when timeout(100.milliseconds)
      end
      writer.close
      select
      when fired.receive
      when timeout(2.seconds) then fail "did not fire at end of file"
      end
    ensure
      writer.close rescue nil
      reader.close rescue nil
    end
  end
end
