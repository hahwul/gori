require "../../spec_helper"
require "json"
require "../../support/jose_keys"

# `gori run jwt` builds its JSON from the shared engine emitters (jwt/present.cr) so the
# CLI and the MCP jwt_* tools stay byte-identical; the text formatter is CLI-only.

# `jwt_token_input` is private CLI glue — reopen the module for a bare-call wrapper.
# (Its STDIN branch is not reachable in-process, and the >1-argument branch aborts.)
module Gori::CLI::Run
  def self.jwt_token_input_for_spec(positional : Array(String)) : String
    jwt_token_input(positional)
  end

  def self.jwt_encode_header_for_spec(token : String?, header : String?, sets : Array(String)) : String
    jwt_encode_header(token, header, sets)
  end
end

describe "gori run jwt" do
  jwt = Gori::Jwt.encode(%({"typ":"JWT"}), %({"sub":"1"}), "HS256", "k")

  it "takes the token from the positional argument, trimmed" do
    # A token pasted from a terminal or piped through a shell routinely arrives with
    # surrounding whitespace/newline; an untrimmed one fails to decode with no clue why.
    Gori::CLI::Run.jwt_token_input_for_spec(["  #{jwt}\n"]).should eq(jwt)
  end

  it "refuses a token whose header and payload both fail to decode, as MCP jwt_decode does" do
    # `not.a.jwt` used to print an empty decode and exit 0 here while MCP refused it.
    Gori::Jwt.decodable?("not.a.jwt").should be_false
    Gori::Jwt.decodable?("plainstring").should be_false
    Gori::Jwt.decodable?(jwt).should be_true
    Gori::Jwt.decodable?("eyJhbGciOiJIUzI1NiJ9").should be_true # a header alone still decodes
    File.read(File.join(__DIR__, "../../../src/gori/cli/run/jwt.cr"))
      .should contain(%(abort "gori run jwt: \#{Jwt::NOT_DECODABLE}" unless Jwt.decodable?(token)))
  end

  it "--set-header patches the token's header, and --header mints without a token (#1701)" do
    patched = Gori::CLI::Run.jwt_encode_header_for_spec(jwt, nil, ["kid=../../dev/null", %(jku="https://a.test/j")])
    JSON.parse(patched).as_h.should eq({"alg" => "HS256", "typ" => "JWT", "kid" => "../../dev/null", "jku" => "https://a.test/j"})
    minted = Gori::CLI::Run.jwt_encode_header_for_spec(nil, nil, ["kid=x"])
    signed = Gori::Jwt.encode(minted, %({"sub":"a"}), "HS256", "k")
    JSON.parse(Gori::Jwt.header_json(signed)).as_h.should eq({"kid" => "x", "alg" => "HS256"})
    Gori::CLI::Run.jwt_encode_header_for_spec(nil, %({"typ":"at+jwt"}), [] of String).should eq(%({"typ":"at+jwt"}))
  end

  it "decode_json carries nested header/payload objects + the signed flag" do
    j = JSON.parse(Gori::Jwt.decode_json(jwt))
    j["type"].as_s.should eq("JWS")
    j["alg"].as_s.should eq("HS256")
    j["header"]["typ"].as_s.should eq("JWT")
    j["payload"]["sub"].as_s.should eq("1")
    j["signed"].as_bool.should be_true
    # A plain 3-part token carries no extra-segment fields — the shape stays clean.
    j["extra_segments"]?.should be_nil
    j["note"]?.should be_nil
  end

  it "decode_json surfaces segments smuggled after a JWS instead of dropping them" do
    # The text decoder WARNS on a >3-segment token (decoder_spec, fix #22) and `verify`
    # REFUSES it, but `decode_json` used to report a clean {type:JWS, signed:true} and drop
    # parts[3..] on the floor — so `gori run jwt --format json` / MCP `jwt_decode` hid data
    # smuggled after a valid-looking JWS prefix. It now rides in `extra_segments` + `note`,
    # keyed on presence the way a JWE is keyed on `type`.
    smuggled = "#{jwt}.SMUGGLED"
    j = JSON.parse(Gori::Jwt.decode_json(smuggled))
    j["type"].as_s.should eq("JWS")
    j["extra_segments"].as_a.map(&.as_s).should eq(["SMUGGLED"])
    j["note"].as_s.should contain("4 dot-separated segments")

    # A five-part blob that is not a decodable JWE (no `enc`) surfaces both extras too, and
    # is NOT reported as a JWE (that discrimination lives in Jwe.parse).
    five = "#{jwt}.extra.more"
    j5 = JSON.parse(Gori::Jwt.decode_json(five))
    j5["type"].as_s.should eq("JWS")
    j5["extra_segments"].as_a.map(&.as_s).should eq(["extra", "more"])
  end

  it "decode_json flags an under-segmented blob instead of reporting a clean JWS" do
    # The other end of the same divergence: a single dotted-less segment is "not a decodable
    # JWT" to `verify` and the text decoder, but decode_json used to report a success-shaped
    # {type:JWS, payload:null, signed:false}. It now carries a `note` (no extra_segments).
    j = JSON.parse(Gori::Jwt.decode_json("eyJhbGciOiJIUzI1NiJ9"))
    j["type"].as_s.should eq("JWS")
    j["signed"].as_bool.should be_false
    j["note"].as_s.should contain("not a decodable token")
    j["extra_segments"]?.should be_nil
  end

  it "verify_json is {alg, verified, code, reason, caveat}, with both explanations on every no" do
    # `--verify --format json` and MCP jwt_verify emit this same object. A script selects on
    # `verified` and branches on `code`. A wrong key used to come back `reason: null`, which
    # read the same as "nothing to explain" (#1370).
    ok = JSON.parse(Gori::Jwt.verify_json(Gori::Jwt.verify(jwt, "k")))
    ok.as_h.keys.should eq(%w[alg verified code reason caveat])
    ok["alg"].as_s.should eq("HS256")
    ok["verified"].as_bool.should be_true
    ok["code"].raw.should be_nil
    ok["reason"].raw.should be_nil
    ok["caveat"].raw.should be_nil

    no = JSON.parse(Gori::Jwt.verify_json(Gori::Jwt.verify(jwt, "wrong")))
    no["verified"].as_bool.should be_false
    no["code"].as_s.should eq("signature_mismatch")
    no["reason"].as_s.should contain("does not verify under this key")

    unsigned = Gori::Jwt.encode("{}", %({"s":1}), "none", "")
    j = JSON.parse(Gori::Jwt.verify_json(Gori::Jwt.verify(unsigned, "k")))
    j["verified"].as_bool.should be_false
    j["code"].as_s.should eq("unsigned")
    j["reason"].as_s.should contain("UNSIGNED")
  end

  it "refuses --verify with no key, but takes an explicit empty secret" do
    # No flag used to verify against the empty secret and print a bare `verified: no`.
    Gori::CLI::Run.jwt_key_refusal(:verify, nil, "").not_nil!.should contain("--secret '' to check the empty secret")
    Gori::CLI::Run.jwt_key_refusal(:verify, nil, "  ").should_not be_nil # a blank --key names nothing
    Gori::CLI::Run.jwt_key_refusal(:verify, "", "").should be_nil        # the empty secret, asked for
    Gori::CLI::Run.jwt_key_refusal(:verify, "s", "").should be_nil
    Gori::CLI::Run.jwt_key_refusal(:verify, nil, "./pub.pem").should be_nil
    Gori::CLI::Run.jwt_key_refusal(:attacks, "s", "").not_nil!.should contain("--attacks takes --key")
    Gori::CLI::Run.jwt_key_refusal(:attacks, nil, "./pub.pem").should be_nil
    # Without --alg the default is HS256, which HMAC-signed with the PEM's own text.
    Gori::CLI::Run.jwt_key_refusal(:encode, nil, "./key.pem", alg_given: false).not_nil!.should contain("--alg")
    Gori::CLI::Run.jwt_key_refusal(:encode, nil, "./key.pem", alg_given: true).should be_nil
    Gori::CLI::Run.jwt_key_refusal(:encode, "s", "", alg_given: false).should be_nil
    # --encode has always signed with the empty secret when given none.
    Gori::CLI::Run.jwt_key_refusal(:encode, nil, "").should be_nil
  end

  it "refuses --secret beside --key, an explicit empty secret included" do
    # `--secret ''` asks for the empty secret by name; beside a --key, the key silently won.
    {:verify, :encode}.each do |action|
      Gori::CLI::Run.jwt_key_refusal(action, "", "./pub.pem").not_nil!.should contain("two names for the same key")
      Gori::CLI::Run.jwt_key_refusal(action, "s", "./pub.pem").should_not be_nil
    end
  end

  # HS256 signed with a public key's PEM text is the algorithm-confusion forgery: it does
  # verify, and the answer says that only a confused server would take it.
  it "marks an HS* token verified with a PEM as alg_confusion, still a yes" do
    forged = Gori::Jwt.encode("{}", %({"s":1}), "HS256", JoseKeys::RSA_PUB)
    v = Gori::Jwt.verify(forged, JoseKeys::RSA_PUB)
    j = JSON.parse(Gori::Jwt.verify_json(v))
    j["verified"].as_bool.should be_true
    j["code"].raw.should be_nil
    j["caveat"].as_s.should eq("alg_confusion")
    j["reason"].as_s.should contain("algorithm confusion")
    lines = Gori::CLI::Run.jwt_verify_lines(v)
    lines.first.should eq("verified: yes (alg HS256, caveat alg_confusion)")
    lines.last.should contain("algorithm confusion")
    Gori::CLI::Run.jwt_verify_status(v).should eq(0)
    # An ordinary secret carries no caveat.
    Gori::Jwt.verify(jwt, "k").caveat.should be_nil
  end

  it "exits 1 unless the token verifies, as cookie --verify does" do
    Gori::CLI::Run.jwt_verify_status(Gori::Jwt.verify(jwt, "k")).should eq(0)
    Gori::CLI::Run.jwt_verify_status(Gori::Jwt.verify(jwt, "wrong")).should eq(1)
    Gori::CLI::Run.jwt_verify_status(Gori::Jwt.verify("#{jwt}.x", "k")).should eq(1)
  end

  it "says so when an HMAC token was checked against the empty secret" do
    # `--secret "$UNSET"` must not read like a real secret that failed.
    v = Gori::Jwt.verify(jwt, "")
    Gori::CLI::Run.jwt_verify_lines(v, empty_secret: true).first.should eq("verified: no (alg HS256, empty secret)")
    Gori::CLI::Run.jwt_verify_lines(v).first.should eq("verified: no (alg HS256)")
    Gori::CLI::Run.jwt_verify_lines(v).last.should start_with("reason: the signature does not verify")
    # An asymmetric token never reads the key as a secret, so the marker would be noise there.
    rs = Gori::Jwt.encode("{}", %({"s":1}), "RS256", JoseKeys::RSA)
    Gori::CLI::Run.jwt_verify_lines(Gori::Jwt.verify(rs, JoseKeys::RSA_PUB), empty_secret: true).first
      .should eq("verified: yes (alg RS256)")
  end

  it "neutralizes the token's alg on BOTH verify lines, not just the reason" do
    # `alg` is read straight off a captured header, so it is attacker-chosen text on its way
    # to a terminal. The `verified:` line interpolated it raw: a header of
    # {"alg":"<ESC>[2J<ESC>]0;pwn<BEL>"} cleared the screen and rewrote the window title.
    esc = 27.chr
    hostile = "#{esc}[2J#{esc}]0;pwn#{7.chr}HS256"
    token = "#{Gori::Jwt.b64url({"alg" => hostile}.to_json)}.#{Gori::Jwt.b64url("{}")}.AAAA"
    lines = Gori::CLI::Run.jwt_verify_lines(Gori::Jwt.verify(token, "k"))
    lines.first.should contain("verified: no")
    lines.each do |line|
      line.should_not contain(esc)
      line.should_not contain(7.chr)
    end
  end

  it "attacks_json carries the alg-confusion rows when a public key is supplied" do
    rs = Gori::Jwt.encode("{}", %({"sub":"a"}), "RS256", JoseKeys::RSA)
    arr = JSON.parse(Gori::Jwt.attacks_json(Gori::Jwt.attacks(rs, JoseKeys::RSA_PUB))).as_a
    rows = arr.select { |a| a["category"].as_s == "alg-confusion" }
    rows.should_not be_empty
    rows.each do |a|
      a["name"].as_s.should contain("public key")
      a["note"].as_s.should contain("HS256")
      a["verified"].as_bool.should be_false # a payload to go try, never a finding
    end
  end

  it "attacks_json is an array of {name, category, note, token}" do
    arr = JSON.parse(Gori::Jwt.attacks_json(Gori::Jwt.attacks(jwt))).as_a
    arr.should_not be_empty
    arr.first["name"].as_s.should_not be_empty
    arr.first["token"].as_s.should contain(".")
    arr.map(&.["category"].as_s).should contain("weak-secret")
  end

  it "gives every generated attack a name, a category, a note and a token" do
    # These four fields are the whole machine contract of `--attacks --format json`; a
    # payload missing one is unusable to a script driving the attacks downstream.
    JSON.parse(Gori::Jwt.attacks_json(Gori::Jwt.attacks(jwt))).as_a.each do |a|
      a["name"].as_s.should_not be_empty
      a["category"].as_s.should_not be_empty
      a["note"].as_s.should_not be_empty
      a["token"].as_s.should_not be_empty
    end
  end

  it "jwt_attack_text prints the category, name, note, and token" do
    a = Gori::Jwt.attacks(jwt).find { |x| x.name == "alg=none" }.not_nil!
    text = Gori::CLI::Output.jwt_attack_text(a)
    text.should contain("[none]")
    text.should contain("alg=none")
    text.should contain(a.token)
  end

  it "keeps the attack text on two lines, token last (so a shell can cut it)" do
    a = Gori::Jwt.attacks(jwt).first
    lines = Gori::CLI::Output.jwt_attack_text(a).lines
    lines.size.should eq(2)
    lines[1].strip.should eq(a.token)
  end
end

describe "gori run jwt --crack output" do
  it "serializes only found, the matching secret, and tried" do
    JSON.parse(Gori::SecretCrack::Result.new("", 2).to_json).as_h.should eq(
      JSON.parse(%({"found":true,"secret":"","tried":2})).as_h)
    JSON.parse(Gori::SecretCrack::Result.new(nil, 7).to_json).as_h.should eq(
      JSON.parse(%({"found":false,"tried":7})).as_h)
  end

  it "names empty hits, counts misses, and keeps control bytes out of the terminal" do
    Gori::CLI::Run.jwt_crack_line(Gori::SecretCrack::Result.new("", 2)).should eq(%(found: "" (2 tried)))
    Gori::CLI::Run.jwt_crack_line(Gori::SecretCrack::Result.new(nil, 7)).should eq("not found (7 tried)")
    Gori::CLI::Run.jwt_crack_line(Gori::SecretCrack::Result.new("\e[2J", 1)).should_not contain('\e')
  end
end

describe "gori run jwt --crack options" do
  it "requires candidates and refuses ignored key or candidate flags before reading stdin" do
    Gori::CLI::Run.jwt_crack_refusal(:crack, [] of String, nil, nil, "").not_nil!.should contain("needs --secrets")
    Gori::CLI::Run.jwt_crack_refusal(:decode, ["x"], nil, nil, "").not_nil!.should contain("--crack only")
    Gori::CLI::Run.jwt_crack_refusal(:verify, [] of String, "file", nil, "").not_nil!.should contain("--crack only")
    Gori::CLI::Run.jwt_crack_refusal(:crack, ["x"], nil, "", "").not_nil!.should contain("not --secret")
    Gori::CLI::Run.jwt_crack_refusal(:crack, ["x"], nil, nil, "key.pem").not_nil!.should contain("not --secret")
    Gori::CLI::Run.jwt_crack_refusal(:crack, [""], nil, nil, "").should be_nil
    Gori::CLI::Run.jwt_crack_refusal(:crack, [] of String, "saved-list", nil, "").should be_nil
  end

  it "exits 0 only on a hit, including the empty secret" do
    Gori::CLI::Run.jwt_crack_status(Gori::SecretCrack::Result.new("", 2)).should eq(0)
    Gori::CLI::Run.jwt_crack_status(Gori::SecretCrack::Result.new(nil, 2)).should eq(1)
  end
end
