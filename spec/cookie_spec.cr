require "./spec_helper"
require "json"

# GOLDEN VECTORS — every cookie below was minted by the REAL library (Flask 3.1 /
# itsdangerous 2.2, Django 6.0, and Rack's documented Base64-Marshal+HMAC scheme) under
# secret "s3cr3t-key" and a fixed clock, then pasted here. They are the ground truth for
# interoperability: if the engine's crypto drifts, `.verify` on these stops returning true.
# Regenerating: see the venv script in the PR that added this file.
private SECRET = "s3cr3t-key"

# {"user_id":42,"admin":true,"name":"alice"}
private FLASK             = "eyJ1c2VyX2lkIjo0MiwiYWRtaW4iOnRydWUsIm5hbWUiOiJhbGljZSJ9.am71Yg.gd2MWkbBsGdhg4rScrYWBdGoj-Q"
private FLASK_COMPRESSED  = ".eJyrVkpJLElUslJyHAWDCijpKBXl56QCY6a0OLVIqRYAhzxtRA.am75Tw.zkCxjFhDiNxL_5Iyoq1GoJNlUBk"
private DJANGO            = "eyJ1c2VyX2lkIjo0MiwiYWRtaW4iOnRydWUsIm5hbWUiOiJhbGljZSJ9:1wqQs6:ofPm07XfGfVUimPfVs9Bdy5M7H0cxBS_265YiN3lQsY"
private DJANGO_SALTED     = "eyJ1c2VyX2lkIjo0MiwiYWRtaW4iOnRydWUsIm5hbWUiOiJhbGljZSJ9:1wqQs6:9xbI_dkuxU80EIQKjrNucKXsYJ2IMbwYIy8_Y6FkKyw" # salt "my.custom.salt"
private DJANGO_COMPRESSED = ".eJyrVkpJLElUslJyHAWDCijpKBXl56QCY6a0OLVIqRYAhzxtRA:1wqR8J:8cg4YrNnvAr1qe7zFsz_Lu83Y4LH95Sq0A7AW1M3RqE"
private DJANGO_SESSION    = "eyJfYXV0aF91c2VyX2lkIjoiMSJ9:1wqQs6:UBVpRFYEZlbUro450HHxNtbw_5mIw2NleDtSo4KHYKw" # signed_cookies SessionStore, Django 6.1.1
private DJANGO_SHA1       = "eyJhIjoxfQ:1wqR8T:8BooTFI1B28NGHSf42JyGt1Or-0"                                   # algorithm sha1, payload {"a":1}
private RACK              = "BAh7BkkiCXVzZXIGOgZFVEkiCmFsaWNlBjsAVA==--9156ef2ac6989f37064259efa196770c3ee052ca"

describe Gori::Cookie do
  describe ".detect" do
    it "distinguishes the three formats by punctuation" do
      Gori::Cookie.detect(FLASK).should eq("flask")
      Gori::Cookie.detect(DJANGO).should eq("django")
      Gori::Cookie.detect(RACK).should eq("rack")
    end

    it "returns nil for something that is none of them" do
      Gori::Cookie.detect("not-a-cookie").should be_nil
    end

    it "prefers Rack over Django when a '--' hex tail is present" do
      # Rack's `--<40 hex>` is the strongest signal; check it wins the ordering.
      Gori::Cookie.detect(RACK).should eq("rack")
    end

    it "detects a Flask/Django cookie whose base64url payload contains a '--' run" do
      # base64url's alphabet includes '-', so two adjacent '-' occur naturally in ~2% of
      # payloads. Rejecting them as "Rack punctuation" made real cookies undetectable, and
      # every surface (CLI/MCP/TUI) then aborts with "unrecognized cookie format" — even
      # when the operator supplies the right secret. Rack is still disambiguated by being
      # tested first and by its 40-hex tail, which neither of these has.
      Gori::Cookie.detect("eyJhIjoxfQ--x.am71Yg.gd2MWkbBsGdhg4rScrYWBdGoj-Q").should eq("flask")
      Gori::Cookie.detect("eyJhIjoxfQ--x:1wqQs6:ofPm07XfGfVUimPfVs9Bdy5M7H0").should eq("django")
    end
  end

  describe "shared helpers" do
    it "base62 round-trips a unix second" do
      Gori::Cookie.base62_encode(1785656674_i64).should eq("1wqQs6")
      Gori::Cookie.base62_decode("1wqQs6").should eq(1785656674_i64)
    end

    it "base62_decode answers nil (not OverflowError) on a segment past Int64" do
      # A crafted Django cookie can carry an arbitrarily long timestamp segment. The
      # accumulator is Int64 and Crystal's arithmetic is overflow-checked, so this used to
      # raise out of decode_text/decode_json and escape as an unhandled crash. `nil` is the
      # channel the callers already speak — they render "(invalid base62 …)" — and it is
      # what the non-base62 character case has always returned. Same contract as the
      # `unix_to_s` rescue immediately below it in the source.
      Gori::Cookie.base62_decode("zzzzzzzzzzzzzzzzzzzzzzzz").should be_nil
      Gori::Cookie.base62_decode("!!!").should be_nil
    end

    it "decodes a Django cookie carrying an oversized timestamp instead of crashing" do
      oversized = "eyJhIjoxfQ:zzzzzzzzzzzzzzzzzzzzzzzz:8BooTFI1B28NGHSf42JyGt1Or-0"
      Gori::Cookie.decode(oversized, "django").should contain("invalid base62")
      Gori::Cookie.decode_json(oversized, "django").should contain(%("timestamp":null))
    end

    it "int_to_b64 is the itsdangerous timestamp codec (plain unix, minimal big-endian)" do
      # The FLASK vector's timestamp segment decodes back to a real unix second.
      seg = FLASK.split('.')[1]
      Gori::Cookie.int_to_b64(Gori::Cookie.b64_to_int?(seg).not_nil!).should eq(seg)
    end

    it "b64_to_int? answers nil (not raise) on an invalid or oversized segment" do
      # The DECODE reader, mirroring the nil contract base62_decode
      # already gives Django, so a mangled Flask timestamp renders "(invalid …)"/null instead
      # of raising CookieError and refusing the whole cookie.
      seg = FLASK.split('.')[1]
      Gori::Cookie.b64_to_int?(seg).should_not be_nil            # a real ts still decodes
      Gori::Cookie.b64_to_int?("@@@bad@@@").should be_nil        # not valid base64
      Gori::Cookie.b64_to_int?("AAAAAAAAAAAAAAAA").should be_nil # decodes to > 8 bytes
    end

    it "b64_to_int? answers nil (not a wrapped-negative) on an 8-byte value past Int64::MAX" do
      # itsdangerous timestamps are UNSIGNED big-endian: an 8-byte segment with the top bit
      # set is a value > Int64::MAX. `n << 8 | byte` is a bitwise op (not overflow-checked),
      # so it used to WRAP to a negative Int64 and render a bogus pre-1970 timestamp for what
      # is really a far-future one. Refuse it — the same contract base62_decode gives Django.
      over = Gori::Cookie.b64url(Bytes[0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]) # 2**64-1
      Gori::Cookie.b64_to_int?(over).should be_nil
      # But an 8-byte value that IS representable (Int64::MAX, top bit clear) still decodes.
      max = Gori::Cookie.b64url(Bytes[0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])
      Gori::Cookie.b64_to_int?(max).should eq(Int64::MAX)
    end

    it "decodes a Flask cookie carrying an oversized (past-Int64) timestamp instead of a negative one" do
      over = Gori::Cookie.b64url(Bytes[0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])
      cookie = "Zm9v.#{over}.c2ln"
      Gori::Cookie.decode(cookie, "flask").should contain("invalid timestamp")
      JSON.parse(Gori::Cookie.decode_json(cookie, "flask"))["timestamp"].raw.should be_nil
    end

    it "detect_django_algo reads sha1/sha256 off the signature byte length" do
      # HMAC-SHA1 is 20 raw bytes, HMAC-SHA256 is 32 — an unambiguous tell with no secret,
      # so a surface can pick the right algorithm for a black-box Django cookie without a
      # flag (the "correct secret reads as ✗ bad key on a SHA-1 app" trap). nil when the
      # cookie is not a 3-part Django token (Flask/Rack have no colons) or the signature is
      # some other length, so the caller falls back to its default.
      Gori::Cookie.detect_django_algo(DJANGO_SHA1).should eq("sha1")
      Gori::Cookie.detect_django_algo(DJANGO).should eq("sha256")
      Gori::Cookie.detect_django_algo(FLASK).should be_nil
      Gori::Cookie.detect_django_algo(RACK).should be_nil
      Gori::Cookie.detect_django_algo("a:b:@@@").should be_nil # non-base64 signature segment
    end
  end

  describe "Flask" do
    it "verifies the golden cookie with the right secret, rejects a wrong one" do
      Gori::Cookie.verify(FLASK, SECRET).should be_true
      Gori::Cookie.verify(FLASK, "wrong").should be_false
    end

    it "re-signs byte-identically (round-trip) with the correct secret" do
      p = Gori::Cookie::Flask.parse(FLASK)
      input = Gori::Cookie::Flask.signing_input(p)
      "#{input}.#{Gori::Cookie::Flask.compute_sig(input, SECRET)}".should eq(FLASK)
    end

    it "decodes the payload, timestamp, and signature" do
      j = JSON.parse(Gori::Cookie.decode_json(FLASK))
      j["format"].as_s.should eq("flask")
      j["payload"]["user_id"].as_i.should eq(42)
      j["payload"]["admin"].as_bool.should be_true
      j["timestamp"].as_i64.should eq(1785656674)
      j["compressed"].as_bool.should be_false
    end

    it "decodes a zlib-compressed payload (leading '.')" do
      j = JSON.parse(Gori::Cookie.decode_json(FLASK_COMPRESSED))
      j["compressed"].as_bool.should be_true
      j["payload"]["role"].as_s.should eq("user")
      Gori::Cookie.verify(FLASK_COMPRESSED, SECRET).should be_true
    end

    it "forges a fresh cookie that verifies under the same secret" do
      forged = Gori::Cookie::Flask.forge(%({"admin":true}), SECRET, 1785656674_i64)
      Gori::Cookie::Flask.verify(forged, SECRET).should be_true
      Gori::Cookie::Flask.verify(forged, "other").should be_false
    end

    it "forges and decodes a payload with a number past Int64, keeping its digits (#1200)" do
      forged = Gori::Cookie::Flask.forge(%({"uid":18446744073709551615,"admin":true}), SECRET, 1785656674_i64)
      Gori::Cookie::Flask.verify(forged, SECRET).should be_true
      Gori::Cookie.decode(forged, "flask").should contain("18446744073709551615")
      Gori::Cookie.decode_json(forged, "flask").should contain(%("uid":18446744073709551615))
    end

    it "decodes a cookie with a mangled timestamp instead of crashing (Django parity)" do
      # A crafted timestamp segment must not refuse the whole cookie: the payload and
      # signature are perfectly readable, and Django already degrades this gracefully.
      bad_ts = FLASK.sub(FLASK.split('.')[1], "@@@bad@@@")
      txt = Gori::Cookie.decode(bad_ts, "flask")
      txt.should contain("invalid timestamp")
      txt.should contain("alice") # the payload is still shown
      JSON.parse(Gori::Cookie.decode_json(bad_ts, "flask"))["timestamp"].raw.should be_nil
    end
  end

  describe "Django" do
    it "verifies with the default salt + sha256, rejects a wrong secret" do
      Gori::Cookie.verify(DJANGO, SECRET).should be_true
      Gori::Cookie.verify(DJANGO, "wrong").should be_false
    end

    it "re-signs byte-identically" do
      p = Gori::Cookie::Django.parse(DJANGO)
      input = Gori::Cookie::Django.signing_input(p)
      "#{input}:#{Gori::Cookie::Django.compute_sig(input, SECRET)}".should eq(DJANGO)
    end

    it "honors a custom salt (the signed-with-salt variant)" do
      # Same payload+ts, different salt → different signature; each verifies under its own.
      Gori::Cookie::Django.verify(DJANGO_SALTED, SECRET, salt: "my.custom.salt").should be_true
      Gori::Cookie::Django.verify(DJANGO_SALTED, SECRET).should be_false # default salt must fail
    end

    # The cookie-session backend signs with plain `signing.dumps(salt=SESSION_SALT)`. gori used
    # to wrap the secret in Django 6.0's `django.http.cookies` prefix for this salt, which only
    # `get_cookie_signer()` applies, so a real session cookie never verified.
    it "verifies a real signed_cookies session cookie under the session salt" do
      Gori::Cookie::Django.verify(DJANGO_SESSION, SECRET, salt: Gori::Cookie::Django::SESSION_SALT).should be_true
      Gori::Cookie::Django.forge(%({"_auth_user_id":"1"}), SECRET, 1785656674_i64,
        salt: Gori::Cookie::Django::SESSION_SALT).should eq(DJANGO_SESSION)
    end

    it "honors the sha1 algorithm variant" do
      Gori::Cookie::Django.verify(DJANGO_SHA1, SECRET, algorithm: "sha1").should be_true
      Gori::Cookie::Django.verify(DJANGO_SHA1, SECRET, algorithm: "sha256").should be_false
    end

    it "decodes a zlib-compressed payload" do
      j = JSON.parse(Gori::Cookie.decode_json(DJANGO_COMPRESSED))
      j["compressed"].as_bool.should be_true
      j["payload"]["role"].as_s.should eq("user")
    end

    it "forges a fresh cookie that verifies" do
      forged = Gori::Cookie::Django.forge(%({"admin":true}), SECRET, 1785656674_i64)
      Gori::Cookie::Django.verify(forged, SECRET).should be_true
    end

    it "forges and decodes a payload with a number past Int64, keeping its digits (#1200)" do
      forged = Gori::Cookie::Django.forge(%({"uid":18446744073709551615}), SECRET, 1785656674_i64)
      Gori::Cookie::Django.verify(forged, SECRET).should be_true
      Gori::Cookie.decode(forged, "django").should contain("18446744073709551615")
    end
  end

  describe "Rack" do
    it "verifies the golden cookie, rejects a wrong secret" do
      Gori::Cookie.verify(RACK, SECRET).should be_true
      Gori::Cookie.verify(RACK, "wrong").should be_false
    end

    it "surfaces the opaque marshalled value as hex + ascii, never verifying" do
      j = JSON.parse(Gori::Cookie.decode_json(RACK))
      j["format"].as_s.should eq("rack")
      j["value_size"].as_i.should eq(28)
      j["signature"].as_s.should eq("9156ef2ac6989f37064259efa196770c3ee052ca")
    end

    it "forges from an opaque base64 value + secret" do
      value = RACK.split("--").first
      Gori::Cookie::Rack.forge(value, SECRET).should eq(RACK) # same value+secret → same cookie
    end

    it "verifies, cracks and re-signs the percent-escaped form Rack puts on the wire" do
      wire = RACK.sub("==--", "%3D%3D--")
      Gori::Cookie.verify(wire, SECRET).should be_true
      Gori::Cookie.crack(wire, ["x", SECRET]).should eq(SECRET)
      Gori::Cookie::Rack.forge(wire.rpartition("--")[0], SECRET).should eq(wire)
      JSON.parse(Gori::Cookie.decode_json(wire))["value_size"].as_i.should eq(28)
    end

    it "escapes a forged value's `+`, which Rack would read back as a space" do
      forged = Gori::Cookie::Rack.forge("a+b/c=", SECRET)
      forged.should start_with("a%2Bb%2Fc%3D--")
      Gori::Cookie.verify(forged, SECRET).should be_true
      Gori::Cookie::Rack.forge(forged.rpartition("--")[0], SECRET).should eq(forged)
    end

    # A cookie is bytes lifted verbatim off the wire, so the tail after "--" need not be valid
    # UTF-8. The hex-tail test used to be a Regex, and PCRE2 RAISES on an invalid byte instead
    # of not matching — `gori run cookie` died with a Crystal backtrace, and `verify`'s "false
    # on a structural parse failure too" contract went with it. Rack is tested FIRST by
    # `detect`, so this reached every caller before the byte-safe Django/Flask predicates ran.
    it "answers, rather than raising, on a signature tail that is not valid UTF-8" do
      bad = "sess--" + "0" * 39 + String.new(Bytes[0xFF])
      Gori::Cookie.detect(bad).should be_nil
      Gori::Cookie.verify(bad, SECRET).should be_false
      expect_raises(Gori::Cookie::CookieError, /unrecognized cookie format/) do
        Gori::Cookie.decode(bad)
      end
      expect_raises(Gori::Cookie::CookieError, /unrecognized cookie format/) do
        Gori::Cookie.crack(bad, ["a", SECRET])
      end
      # Pinned to rack, the parse failure is still a CookieError, not an ArgumentError.
      expect_raises(Gori::Cookie::CookieError, /40-char hex/) do
        Gori::Cookie.decode(bad, "rack")
      end
    end

    # The byte-level hex test has to keep the Regex's exact charset and length.
    it "keeps the 40-hex tail rule, either case and that length only" do
      Gori::Cookie.detect("v--" + "AbCdEf0123" * 4).should eq("rack")
      Gori::Cookie.detect("v--" + "0" * 39).should be_nil
      Gori::Cookie.detect("v--" + "0" * 41).should be_nil
      Gori::Cookie.detect("v--" + "g" * 40).should be_nil
    end
  end

  describe ".crack" do
    it "finds the planted secret in a small wordlist (per format)" do
      list = ["foo", "bar", "s3cr3t-key", "baz"]
      Gori::Cookie.crack(FLASK, list).should eq(SECRET)
      Gori::Cookie.crack(DJANGO, list).should eq(SECRET)
      Gori::Cookie.crack(RACK, list).should eq(SECRET)
    end

    it "passes cancellation through every format before trying a matching secret" do
      [FLASK, DJANGO, RACK].each do |cookie|
        Gori::Cookie.crack(cookie, [SECRET], stop: -> { true }).should be_nil
        Gori::Cookie.crack(cookie, [SECRET]).should eq(SECRET)
      end
    end

    it "returns nil when no candidate matches" do
      Gori::Cookie.crack(FLASK, ["a", "b", "c"]).should be_nil
    end

    it "reuses the fuzzer payload-source model (InlineList / WordlistFile)" do
      Gori::Cookie.crack(RACK, Gori::Fuzz::InlineList.new(["x", SECRET])).should eq(SECRET)
    end

    it "yields to other fibers during a long wordlist (the proxy keeps running)" do
      ran = false
      spawn { ran = true }
      Gori::Cookie.crack(FLASK, Array.new(100_000) { |i| "w#{i}" }).should be_nil
      ran.should be_true
    end

    # The last base64url character of a 20- or 32-byte signature has unused bits, so other
    # characters decode to the same bytes. The framework compares the text and refuses them.
    it "agrees with verify on a signature spelled another way" do
      {FLASK.rchop('Q') + "R", FLASK + "="}.each do |respelled|
        Gori::Cookie.verify(respelled, SECRET).should be_false
        Gori::Cookie.crack(respelled, [SECRET]).should be_nil
      end
    end
  end

  it "decodes a small compressed cookie into a bounded text, its values all there" do
    io = IO::Memory.new
    json = "#{"[" * 500}#{"0," * 100_000}7#{"]" * 500}"
    Compress::Zlib::Writer.open(io, &.write(json.to_slice))
    cookie = ".#{Gori::Cookie.b64url(io.to_slice)}.am71Yg.gd2MWkbBsGdhg4rScrYWBdGoj-Q"
    cookie.bytesize.should be < 2000
    text = Gori::Cookie.decode(cookie)
    text.bytesize.should be < Gori::RawJson::DISPLAY_CAP
    text.should contain("0,7]")
  end

  # The module-level salt/algorithm keywords added for the Cookie tab (a Django SESSION cookie
  # signs under a non-default salt, so verify/crack need to thread them). Existing three-argument
  # calls sign under the format defaults, unchanged.
  describe "salt / algorithm keywords" do
    it "verify threads a custom Django salt through the module facade" do
      Gori::Cookie.verify(DJANGO_SALTED, SECRET, "django", salt: "my.custom.salt").should be_true
      Gori::Cookie.verify(DJANGO_SALTED, SECRET, "django").should be_false # default salt must fail
    end

    it "verify threads the Django sha1 algorithm through the module facade" do
      Gori::Cookie.verify(DJANGO_SHA1, SECRET, "django", algorithm: "sha1").should be_true
      Gori::Cookie.verify(DJANGO_SHA1, SECRET, "django", algorithm: "sha256").should be_false
    end

    it "crack threads salt so a salted Django cookie is cracked under the right salt" do
      list = ["foo", SECRET, "bar"]
      Gori::Cookie.crack(DJANGO_SALTED, list, "django", salt: "my.custom.salt").should eq(SECRET)
      Gori::Cookie.crack(DJANGO_SALTED, list, "django").should be_nil # wrong salt, no match
    end

    it "leaves the default-salt three-argument path unchanged" do
      Gori::Cookie.verify(FLASK, SECRET).should be_true
      Gori::Cookie.verify(DJANGO, SECRET).should be_true
    end
  end

  describe "error handling" do
    it "raises CookieError on an unrecognized format" do
      expect_raises(Gori::Cookie::CookieError, /unrecognized/) do
        Gori::Cookie.decode("plain-text-not-a-cookie")
      end
    end

    it "raises CookieError on a malformed cookie of a known shape" do
      expect_raises(Gori::Cookie::CookieError) do
        Gori::Cookie::Django.parse("only:two") # needs three colon-parts
      end
    end

    it "verify returns false (not raise) on a structurally broken cookie" do
      Gori::Cookie.verify("a.b", SECRET).should be_false
    end

    it "raises CookieError on invalid forge payload JSON" do
      expect_raises(Gori::Cookie::CookieError, /invalid payload JSON/) do
        Gori::Cookie::Flask.forge("{not json", SECRET, 0_i64)
      end
    end
  end
end

describe "Gori::Cookie.decode_json" do
  # A cookie's payload is whatever its issuer put there; one that is not UTF-8 used to make the
  # whole document invalid JSON.
  it "stays valid UTF-8 JSON when the payload is not" do
    payload = Base64.urlsafe_encode(Bytes[0x7b, 0x22, 0x75, 0x22, 0x3a, 0x22, 0xff, 0x22, 0x7d], padding: false)
    json = Gori::Cookie.decode_json("#{payload}.Zm9v.c2ln", "flask")
    json.valid_encoding?.should be_true
    JSON.parse(json)
  end
end

# A value pasted straight from a header decoded `session=<flask>` as Flask with the name glued
# onto the payload, and `<cookie>; Path=/` with the attributes glued onto the signature.
describe "Gori::Cookie.locate" do
  it "leaves a bare cookie as it is, padded Rack included" do
    [FLASK, FLASK_COMPRESSED, DJANGO, RACK].each { |c| Gori::Cookie.locate(c).should eq(c) }
  end

  it "takes the cookie out of a Cookie pair and a Set-Cookie value" do
    Gori::Cookie.locate("session=#{FLASK}").should eq(FLASK)
    Gori::Cookie.locate("theme=dark; session=#{DJANGO}").should eq(DJANGO)
    Gori::Cookie.locate("#{FLASK}; Path=/; HttpOnly").should eq(FLASK)
    Gori::Cookie.locate("rack.session=#{RACK}; Expires=Wed, 21 Oct 2026 07:28:00 GMT").should eq(RACK)
  end

  it "finds nothing in a value that holds no decodable cookie" do
    Gori::Cookie.locate("session=a.b.c").should be_nil
    Gori::Cookie.locate("not-a-cookie").should be_nil
  end
end

describe "Gori::Cookie.algorithm_error" do
  it "names an unknown algorithm, and one the format cannot sign with" do
    {"flask", "rack"}.each do |format|
      Gori::Cookie.algorithm_error(format, "sha1").should be_nil
      Gori::Cookie.algorithm_error(format, "sha256").not_nil!.should contain("#{format} cookies are signed with sha1 only")
    end
    {"sha1", "sha256"}.each { |a| Gori::Cookie.algorithm_error("django", a).should be_nil }
    {"flask", "django", nil}.each { |f| Gori::Cookie.algorithm_error(f, "md5").not_nil!.should contain("unknown algorithm") }
  end
end
