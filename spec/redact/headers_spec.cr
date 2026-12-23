require "../spec_helper"
require "../../src/gori/redact/headers"

describe "Gori::Redact.sensitive_header?" do
  it "matches the credential header names in any casing, padding included" do
    %w[Authorization proxy-authorization COOKIE Set-Cookie x-api-key Api-Key X-Auth-Token X-Amz-Security-Token].each do |n|
      Gori::Redact.sensitive_header?(n).should be_true
    end
    Gori::Redact.sensitive_header?(" Cookie ").should be_true
  end

  it "leaves every other header alone" do
    %w[Host Accept Content-Type X-Api-Keys Cookie2].each do |n|
      Gori::Redact.sensitive_header?(n).should be_false
    end
  end
end

describe "Gori::Redact.redacted_value" do
  it "withholds a credential header's whole value" do
    Gori::Redact.redacted_value("Authorization", "Bearer abc.def").should eq("[REDACTED]")
    Gori::Redact.redacted_value("Cookie", "sid=1; theme=dark").should eq("[REDACTED]")
  end

  it "keeps a Set-Cookie's name and attributes, never its value" do
    Gori::Redact.redacted_value("set-cookie", "session=9f2c; Path=/; Secure; HttpOnly; SameSite=Lax")
      .should eq("session=[REDACTED]; Path=/; Secure; HttpOnly; SameSite=Lax")
    Gori::Redact.redacted_value("Set-Cookie", "tracking_id=u-51; Max-Age=31536000; Expires=Wed, 21 Oct 2026 07:28:00 GMT")
      .should eq("tracking_id=[REDACTED]; Max-Age=31536000; Expires=Wed, 21 Oct 2026 07:28:00 GMT")
    Gori::Redact.redacted_value("Set-Cookie", "opaque").should eq("[REDACTED]")
  end

  it "redacts a segment that is not a known attribute, and a comma-folded second cookie" do
    out = Gori::Redact.redacted_value("Set-Cookie", "a=1; Path=/, b=secret2; HttpOnly; x-note=tok")
    out.should eq("a=[REDACTED]; Path=[REDACTED]; HttpOnly; [REDACTED]")
    out.should_not contain("secret2")
    out.should_not contain("tok")
  end
end

describe "Gori::Redact.credential_start_line?" do
  it "recognizes a credential in place of the start line without mistaking a URL or a later header for one" do
    Gori::Redact.credential_start_line?(" cOoKiE : sid=value\r\n".to_slice).should be_true
    Gori::Redact.credential_start_line?("Cookie http://h/path HTTP/1.1\r\n".to_slice).should be_false
    Gori::Redact.credential_start_line?("GET / HTTP/1.1\nAuthorization: Bearer token".to_slice).should be_false
  end
end

describe "Gori::Redact.redact_head" do
  it "reports a withheld field even when its captured value already looks redacted" do
    head = "X-Public: visible\r\n Authorization: [REDACTED]\r\n\r\n"
    Gori::Redact.redact_head_with_status(head, false).should eq({head, true})
    Gori::Redact.redact_head_with_status(head, true).should eq({head, false})
  end

  it "withholds incomplete Set-Cookie attributes when the displayed head is capped" do
    head = "Set-Cookie: sid=value; Path=/, second"
    Gori::Redact.redact_head(head, truncated: true).should eq("Set-Cookie: [REDACTED]")
    Gori::Redact.redact_head(head, include_sensitive: true, truncated: true).should eq(head)
  end
end

describe "Gori::Redact.placeholder_headers" do
  it "names the credential headers that hold the mask, and only those" do
    head = "GET / HTTP/1.1\r\nCookie: [REDACTED]\r\nSet-Cookie: a=[REDACTED]; Path=/\r\nX-Note: [REDACTED]\r\n" \
           "Authorization: Bearer t\r\n\r\nApi-Key: [REDACTED]"
    Gori::Redact.placeholder_headers(head).should eq(["cookie", "set-cookie"])
    Gori::Redact.valued_headers(head).should eq(["authorization"])
  end
end

private def with_salt(salt : String, mint : Proc(Nil)? = nil, &)
  before = {Gori::Redact.salt, Gori::Redact.mint}
  Gori::Redact.salt = salt
  Gori::Redact.mint = mint
  yield
ensure
  before.try { |(s, m)| Gori::Redact.salt = s; Gori::Redact.mint = m }
end

# Every credential read `[REDACTED]`, so two users' cookies looked like one.
describe "Gori::Redact.mask" do
  it "tells two values apart and gives one value one tag, however the caller holds it" do
    with_salt("spec-salt") do
      alice = Gori::Redact.mask("sid=alice")
      alice.should match(/\A\[REDACTED:[0-9a-f]{8}\]\z/)
      alice.should_not eq(Gori::Redact.mask("sid=bob"))
      alice.should eq(Gori::Redact.placeholder("sid=alice"))
      Gori::Redact.redact_head("GET / HTTP/1.1\r\nCookie:   sid=alice \r\n\r\n")
        .should eq("GET / HTTP/1.1\r\nCookie: #{alice}\r\n\r\n")
      # A bound cookie's value reads the same in the Set-Cookie that gave it.
      Gori::Redact.redacted_value("Set-Cookie", "sid=v1; Path=/; HttpOnly")
        .should eq("sid=#{Gori::Redact.mask("v1")}; Path=/; HttpOnly")
    end
  end

  it "leaves a value that is already a mask as it is" do
    with_salt("spec-salt") do
      tagged = Gori::Redact.mask("sid=alice")
      Gori::Redact.mask(tagged).should eq(tagged)
      Gori::Redact.mask("[REDACTED]").should eq("[REDACTED]")
      # Only the exact shape: a value that starts like one is a value.
      ["[REDACTED:zzzzzzzz]", "[REDACTED:0123456789]", "[REDACTED:é12345]"].each do |v|
        Gori::Redact.mask(v).should_not eq(v)
      end
    end
  end

  it "carries no tag for a clipped value, which would differ from the whole one's" do
    with_salt("spec-salt") do
      Gori::Redact.redact_head("Cookie: sid=ali", truncated: true).should eq("Cookie: [REDACTED]")
    end
  end

  # Scrubbed, `\xFF` and `\xFD` are one character, and some callers hold the value scrubbed.
  it "carries no tag for a value that is not valid UTF-8" do
    with_salt("spec-salt") do
      raw = String.new(Bytes[0x73, 0x69, 0x64, 0x3d, 0xff])
      Gori::Redact.mask(raw).should eq("[REDACTED]")
      Gori::Redact.mask(raw.scrub).should eq("[REDACTED]")
    end
  end

  it "asks for a key once, and only while it has none" do
    asked = 0
    with_salt("", -> { asked += 1; nil }) do
      3.times { Gori::Redact.mask("sid=alice").should eq("[REDACTED]") }
      asked.should eq(1)
    end
    with_salt("", -> { Gori::Redact.salt = "made"; nil }) do
      Gori::Redact.mask("sid=alice").should start_with("[REDACTED:")
    end
  end

  it "is recognized with a tag where a write would save it over a credential" do
    with_salt("spec-salt") do
      head = "GET / HTTP/1.1\r\nCookie: #{Gori::Redact.mask("sid=alice")}\r\nAuthorization: Bearer t\r\n\r\n"
      Gori::Redact.placeholder_headers(head).should eq(["cookie"])
      Gori::Redact.valued_headers(head).should eq(["authorization"])
    end
  end
end
