require "./support/unit"
require "../src/gori/open_files"

describe Gori::OpenFiles do
  it "tells the open-file limit from a failure of the target" do
    Gori::OpenFiles.exhausted?(Socket::ConnectError.from_os_error("connect", Errno::EMFILE)).should be_true
    Gori::OpenFiles.exhausted?(Socket::Error.from_os_error("socket", Errno::ENFILE)).should be_true
    Gori::OpenFiles.exhausted?(Socket::ConnectError.from_os_error("connect", Errno::ECONNREFUSED)).should be_false
    Gori::OpenFiles.exhausted?(IO::TimeoutError.new("timed out")).should be_false
  end

  {% unless flag?(:win32) %}
    it "raises the soft limit to what a run needs, and never lowers it" do
      limit = -> { LibC.getrlimit(LibC::RLIMIT_NOFILE, out now); now }
      before = limit.call
      begin
        low = before
        low.rlim_cur = {before.rlim_cur, 512}.min
        LibC.setrlimit(LibC::RLIMIT_NOFILE, pointerof(low)).should eq(0)
        Gori::OpenFiles.raise_limit
        raised = limit.call
        raised.rlim_cur.should eq({before.rlim_max, Gori::OpenFiles::WANTED}.min)
        raised.rlim_max.should eq(before.rlim_max)
        Gori::OpenFiles.raise_limit
        limit.call.rlim_cur.should eq(raised.rlim_cur)
      ensure
        LibC.setrlimit(LibC::RLIMIT_NOFILE, pointerof(before))
      end
    end
  {% end %}
end
