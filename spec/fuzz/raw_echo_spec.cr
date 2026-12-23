require "../spec_helper"

private alias F = Gori::Fuzz

private HTML_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n\r\n"

private def head(type : String?) : String
  type ? "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n" : "HTTP/1.1 200 OK\r\n\r\n"
end

private def echo?(body : String, payload : String, *, head : String = HTML_HEAD, page : String? = nil,
                  payloads : Array(String) = [payload], position : Int32? = 0) : Bool
  job = F::Job.new(0_i64, payloads, position, "GET / HTTP/1.1\r\n\r\n".to_slice)
  samples = [F::BaselineSample.new(F::Metrics.new(200, 1_i64, 1, 1, 1_i64), 6, body: page.try(&.to_slice))]
  F::RawEcho.in?(job, head.to_slice, body.to_slice, samples)
end

describe Gori::Fuzz::RawEcho do
  it "is a payload's < or \" given back byte for byte" do
    echo?("<p><script>alert(1)</script></p>", "<script>alert(1)</script>").should be_true
    echo?(%(<input value="" onfocus=alert(1) x="">), %(" onfocus=alert(1) x=")).should be_true
  end

  it "is not an escaped echo, in any of the ways a page escapes one" do
    xss = "<script>alert(1)</script>"
    echo?("<p>#{HTML.escape(xss)}</p>", xss).should be_false
    echo?("<a href='/?q=#{URI.encode_www_form(xss)}'>", xss).should be_false
    echo?(%(<script>q="\\u003cscript\\u003ealert(1)"</script>), xss).should be_false
  end

  it "is not a payload with neither, or with only a single quote" do
    echo?("<p>1 OR 1=1</p>", "1 OR 1=1").should be_false
    echo?("<p>' OR '1'='1</p>", "' OR '1'='1").should be_false
  end

  # The payload's bytes are all inside its own JavaScript-escaped form.
  it "tells a leading quote a backslash escapes from one that is live" do
    js = %(";alert(1)//)
    echo?(%(<script>q="\\";alert(1)//"</script>), js).should be_false
    echo?(%(<script>q="";alert(1)//"</script>), js).should be_true
    echo?(%(<script>q="\\\\";alert(1)//"</script>), js).should be_true # an escaped backslash
    echo?(%(<p title="\\"><b>x">), %("><b>x)).should be_true           # no escape in HTML
  end

  it "counts only where a browser parses markup" do
    body = "<b>x</b>"
    ["text/html", "Application/XHTML+XML", "image/svg+xml", "text/xml", "application/xml; charset=utf-8", nil].each do |t|
      echo?(body, body, head: head(t)).should be_true, t.inspect
    end
    ["application/json", "text/plain", "text/css", "application/javascript", "image/png"].each do |t|
      echo?(body, body, head: head(t)).should be_false, t
    end
  end

  it "reads a JSON document with no declared type as JSON" do
    echo?(%( {"q":"<b>x</b>"}), "<b>x</b>", head: head(nil)).should be_false
    echo?("no results for <b>x</b>", "<b>x</b>", head: head(nil)).should be_true
  end

  it "is not a payload the page holds anyway, or one of a byte or two" do
    page = "<p><b>Search</b></p>"
    echo?("#{page}<b>", "<b>", page: page).should be_false
    echo?("#{page}<i>", "<i>", page: page).should be_true
    echo?("<p>\"</p>", "\"").should be_false
    echo?("<p>\"></p>", "\">").should be_false
  end

  it "looks for a percent-encoded payload as the server decodes it" do
    echo?("<p><svg onload=x></p>", "%3Csvg+onload%3Dx%3E").should be_true
    echo?("<p>%3Csvg+onload%3Dx%3E</p>", "%3Csvg+onload%3Dx%3E").should be_false
  end

  it "reads only the position a sniper row filled, and every one otherwise" do
    list = ["<i>default</i>", "plain"]
    echo?("<i>default</i>", "", payloads: list, position: 1).should be_false
    echo?("<i>default</i>", "", payloads: list, position: nil).should be_true
  end
end
