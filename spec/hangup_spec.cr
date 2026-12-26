require "./support/unit"
require "../src/gori/hangup"

{% unless flag?(:win32) %}
  # `nohup gori run …` is the operator asking for a run that outlives the terminal.
  describe Gori::Hangup do
    it "leaves HUP alone when gori was started with it ignored" do
      Signal::HUP.ignore
      Gori::Hangup.ignored?.should be_true
      Gori::Hangup.trap { }
      Gori::Hangup.ignored?.should be_true
    ensure
      Signal::HUP.reset
    end

    it "calls the block otherwise" do
      Signal::HUP.reset
      Gori::Hangup.ignored?.should be_false
      heard = Channel(Signal).new(1)
      Gori::Hangup.trap { |sig| heard.send(sig) }
      Process.signal(Signal::HUP, Process.pid)
      select
      when sig = heard.receive then sig.should eq(Signal::HUP)
      when timeout(5.seconds) then fail "no HUP"
      end
    ensure
      Signal::HUP.reset
    end
  end
{% end %}
