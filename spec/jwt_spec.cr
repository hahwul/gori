require "./spec_helper"
require "./support/jose_keys"

private TOKEN = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxIn0.x"

# A value pasted straight from a header (`Bearer <t>`) decoded `Bearer eyJ…` as the header
# segment, which then read as undecodable.
describe "Gori::Jwt.locate" do
  it "leaves a bare token as it is" do
    Gori::Jwt.locate(TOKEN).should eq(TOKEN)
    Gori::Jwt.locate(" #{TOKEN}\n").should eq(TOKEN)
  end

  it "takes the token out of an Authorization or Cookie value" do
    Gori::Jwt.locate("Bearer #{TOKEN}").should eq(TOKEN)
    Gori::Jwt.locate("session=#{TOKEN}; Path=/").should eq(TOKEN)
  end

  it "returns a value with no token unchanged, for the caller's refusal" do
    Gori::Jwt.locate("Bearer nothing-here").should eq("Bearer nothing-here")
  end

  it "leaves a padded bare token whole" do
    padded = "eyJhbGciOiJIUzI1NiIsImtpZCI6IjEifQ==.eyJzdWIiOiJhYiJ9.iTm7XUMtIaUbNDXTAWEAJzId80UV9rC28zL8nVLE7RE="
    Gori::Jwt.locate(padded).should eq(padded)
    Gori::Jwt.verify(Gori::Jwt.locate(padded), "secret").verified.should be_true
  end

  it "rejoins a bare token wrapped across lines, at any position" do
    signed = Gori::Jwt.encode(%({"typ":"JWT"}), %({"sub":"1","role":"user"}), "HS256", "secret")
    (1...signed.size).each do |at|
      Gori::Jwt.locate("#{signed[0, at]}\n#{signed[at..]}").should eq(signed)
    end
    Gori::Jwt.locate("#{signed[0, 30]}\r\n  #{signed[30, 30]}\r\n  #{signed[60..]}").should eq(signed)
  end

  it "never glues a word onto a wrapped token" do
    signed = Gori::Jwt.encode(%({"typ":"JWT"}), %({"sub":"1","role":"user"}), "HS256", "secret")
    %w[EOF foo Thanks 2 --].each do |word|
      Gori::Jwt.locate("#{signed[0, 50]}\n#{signed[50..]}\n#{word}").should eq(signed)
    end
    %w[= ===== EOF].each do |line|
      Gori::Jwt.locate("#{signed}\n#{line}").should eq(signed)
      Gori::Jwt.locate("#{signed[0, 50]}\n#{signed[50..]}\n#{line}").should eq(signed)
    end
    Gori::Jwt.locate("#{signed[0, 50]}\n#{signed[50..]}AAAA").should eq(signed)
    Gori::Jwt.locate("#{signed[0, 10]}\n#{signed[10..]}\nEOF").should eq(signed)
    # A signature one character short stays short: padding lines are not its missing text.
    short = signed[0...-1]
    Gori::Jwt.locate("#{short}=\n=").should_not eq("#{short}==")
    Gori::Jwt.locate("#{short}\n=\n=\n=").should eq(short)
    # 170 more characters reach the width of a 3072-bit RSA signature.
    rs = Gori::Jwt.encode("{}", %({"sub":"1"}), "RS256", JoseKeys::RSA)
    Gori::Jwt.locate("#{rs}\n#{"A" * 170}").should eq(rs)
    Gori::Jwt.locate("#{rs[0, 200]}\n#{rs[200..]}").should eq(rs)
  end

  it "rejoins a wrapped token whose alg is not the canonical spelling" do
    signed = Gori::Jwt.encode(%({"typ":"JWT"}), %({"sub":"1"}), "HS256", "secret")
    low = "#{Gori::Jwt.b64url(%({"alg":"hs256","typ":"JWT"}))}#{signed[signed.index!('.')..]}"
    Gori::Jwt.locate("#{low[0, 40]}\n#{low[40..]}").should eq(low)
  end

  it "never glues the text after a whole token onto its signature" do
    signed = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", "secret")
    ["#{signed} admin", "#{signed}\n200 OK", "#{signed}\tuser1", "#{signed}\nexpires"].each do |pasted|
      Gori::Jwt.locate(pasted).should eq(signed)
    end
    unsigned = signed.rpartition('.')[0]
    Gori::Jwt.locate("#{unsigned}\n#{unsigned}").should eq(unsigned)
    Gori::Jwt.locate("#{unsigned}\nfoo").should eq(unsigned)
    none = Gori::Jwt.encode("{}", %({"sub":"1"}), "none", "")
    Gori::Jwt.locate("#{none}\nnext").should eq(none)
    cut = signed[0, signed.index!('.') + 8]
    Gori::Jwt.locate("#{cut}\nexample.com").should_not contain("example")
    stripped = "#{unsigned}."
    Gori::Jwt.locate("#{stripped}\nword").should eq(stripped)
    Gori::Jwt.locate("#{unsigned}\nexample.com").should eq(unsigned)
  end

  it "takes a padded token out of a header value whole" do
    padded = "eyJhbGciOiJIUzI1NiIsImtpZCI6IjEifQ==.eyJzdWIiOiJhYiJ9.iTm7XUMtIaUbNDXTAWEAJzId80UV9rC28zL8nVLE7RE="
    Gori::Jwt.locate("Bearer #{padded}").should eq(padded)
    Gori::Jwt.locate("sid=#{padded}; Path=/").should eq(padded)
  end

  it "leaves a malformed bare token whole, rather than decoding its claims as the header" do
    Gori::Jwt.locate("xyz.eyJzdWIiOiIxIn0.sig").should eq("xyz.eyJzdWIiOiIxIn0.sig")
  end
end

describe "Gori::Jwt.from_flow" do
  it "finds a DPoP proof in the request header" do
    head = "GET / HTTP/1.1\r\nDPoP: #{TOKEN}\r\n\r\n".to_slice
    found = Gori::Jwt.from_flow("/", head, nil, nil, nil)
    found.map(&.token).should eq([TOKEN])
    found.map(&.location).should eq(["DPoP"])
  end
  it "finds a token behind a non-Bearer scheme, in a quoted cookie and in an encoded query value" do
    head = "GET / HTTP/1.1\r\nAuthorization: JWT #{TOKEN}\r\n\r\n".to_slice
    Gori::Jwt.from_flow("/", head, nil, nil, nil).map(&.token).should eq([TOKEN])
    head = %(GET / HTTP/1.1\r\nCookie: sid="#{TOKEN}"\r\n\r\n).to_slice
    Gori::Jwt.from_flow("/", head, nil, nil, nil).map(&.token).should eq([TOKEN])
    Gori::Jwt.from_flow("/cb?auth=Bearer%20#{TOKEN}", nil, nil, nil, nil).map(&.token).should eq([TOKEN])
  end

  # Each miss raises: 2 MiB of them, 4 KB as gzip, stopped the pane for 11 s.
  it "gives up on a body of token look-alikes, after the ones before them" do
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice
    body = "#{TOKEN} #{"eyJh.eyJh.a " * 170_000}"
    started = Time.instant
    Gori::Jwt.from_flow("/", nil, nil, head, body.to_slice).map(&.token).should eq([TOKEN])
    (Time.instant - started).should be < 2.seconds
  end

  it "does not count ordinary values as misses" do
    query = (0..Gori::Jwt::LOCATE_MISSES).join('&') { |i| "k#{i}=v" }
    Gori::Jwt.from_flow("/?#{query}&t=#{TOKEN}", nil, nil, nil, nil).map(&.token).should eq([TOKEN])
  end

  # One request to `/?x=%ff` made the flow unreadable, and opening it three times ended the TUI.
  it "reads past a value that is not UTF-8, and still finds the token beside it" do
    head = "GET / HTTP/1.1\r\nAuthorization: x \xff\r\nCookie: a=\xff; s=\"#{TOKEN}\xff\"\r\nDPoP: \xff;\r\n\r\n".to_slice
    Gori::Jwt.from_flow("/?x=%ff%20", head, nil, head, nil).map(&.token).should eq([TOKEN, TOKEN].uniq)
    Gori::Jwt.locate("Bearer \xff").should eq("Bearer \xff")
  end
end
