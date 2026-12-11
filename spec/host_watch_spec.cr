require "./spec_helper"

# A stand-in for the host, killed and reaped on every platform.
private def with_helper_process(&)
  helper = {% if flag?(:win32) %}
             Process.new("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep -Seconds 30"])
           {% else %}
             Process.new("sleep", ["30"])
           {% end %}
  parent = Gori::HostWatch::Parent.new(helper.pid.to_i64)
  begin
    yield helper, parent
  ensure
    parent.close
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
    with_helper_process do |helper, parent|
      parent.gone?.should be_false
      kill_and_reap(helper)
      parent.gone?.should be_true
    end
  end

  {% if flag?(:win32) %}
    it "distinguishes a protected Windows system process from an invalid PID" do
      expect_raises(RuntimeError, /OpenProcess/) { Gori::HostWatch::Parent.new(4_i64) }
      Gori::HostWatch::Parent.new(UInt32::MAX.to_i64 + 1).gone?.should be_true
    end
  {% else %}
    it "recognizes the original parent on systems with reparenting" do
      Gori::HostWatch::Parent.new(Process.ppid.to_i64).own_parent?.should be_true
      Gori::HostWatch::Parent.new(Process.pid.to_i64).own_parent?.should be_false
    end
  {% end %}

  it "keeps watching while the process lives and fires once, within an interval, when it exits" do
    with_helper_process do |helper, parent|
      fired = Channel(Nil).new(4)
      stop = Gori::HostWatch.watch_parent(parent, 20.milliseconds) { fired.send(nil) }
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
    parent = Gori::HostWatch::Parent.new(Process.pid.to_i64)
    begin
      stop = Gori::HostWatch.watch_parent(parent, 10.milliseconds, -> { polls += 1; gone }) { fired.send(nil) }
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
    ensure
      parent.close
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
