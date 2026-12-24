require "./support/unit"
require "./support/settings"
require "../src/gori/secret_crack"

# The same cheap candidate for as long as `span` lasts, so a fast machine cannot finish early.
private struct EndlessCandidates
  def initialize(@span : Time::Span)
  end

  def each(& : String ->) : Nil
    started = Time.instant
    while Time.instant - started < @span
      yield "wrong"
    end
  end
end

describe Gori::SecretCrack do
  it "streams inline values before a saved wordlist, preserving empty lines and spaces" do
    with_wordlist_home do |dir|
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "jwt-secrets.txt"), "\n spaced \nlast\n")
      source = Gori::SecretCrack::Candidates.new(["inline"], "jwt-secrets.txt")
      values = [] of String
      source.each { |v| values << v }
      values.should eq(["inline", "", " spaced ", "last"])
    end
  end

  it "does not open the file after an inline hit, and surfaces missing files otherwise" do
    source = Gori::SecretCrack::Candidates.new(["hit"], "/missing/gori-wordlist")
    Gori::SecretCrack.search(source, "hit") { |s| s }.tried.should eq(1)
    expect_raises(Gori::Error, "wordlist not found") do
      Gori::SecretCrack.search(source, "miss") { |s| s }
    end
  end

  it "reports zero attempts when cancelled before starting" do
    result = Gori::SecretCrack.search(["hit"], "hit", -> { true }) { |s| s }
    result.tried.should eq(0)
    result.stopped.should be_true
  end

  it "yields after an expensive candidate instead of waiting for the count stride" do
    stop = false
    spawn { stop = true }
    result = Gori::SecretCrack.search(Array.new(4096, "wrong"), "hit", -> { stop }) do |candidate|
      deadline = Time.instant + 12.milliseconds
      while Time.instant < deadline
        # Deliberately CPU-bound: sleep would yield without exercising the search's budget.
      end
      candidate
    end
    result.stopped.should be_true
    result.tried.should be <= 1
  end

  it "shares the thread by time, however cheap the candidates are" do
    turns = 0
    done = false
    spawn do
      until done
        turns += 1
        Fiber.yield
      end
    end
    Gori::SecretCrack.search(EndlessCandidates.new(40.milliseconds), "hit") { |s| s }
    done = true
    turns.should be >= 3
  end

  describe Gori::SecretCrack::Hmac do
    # Key lengths either side of both block sizes (64 and 128): a longer key is hashed first.
    it "agrees with OpenSSL::HMAC on every key length, over one reused context" do
      {OpenSSL::Algorithm::SHA1, OpenSSL::Algorithm::SHA256, OpenSSL::Algorithm::SHA384,
       OpenSSL::Algorithm::SHA512}.each do |algorithm|
        Gori::SecretCrack::Hmac.open(algorithm) do |hmac|
          {0, 1, 63, 64, 65, 127, 128, 129, 1000}.each do |size|
            {"", "x", "y" * 500}.each do |data|
              key = "k" * size
              hmac.digest(key.to_slice, data.to_slice).should eq(OpenSSL::HMAC.digest(algorithm, key, data))
            end
          end
        end
      end
    end

    it "takes its own result as the next key, as Flask's derived key is" do
      Gori::SecretCrack::Hmac.open(OpenSSL::Algorithm::SHA1) do |hmac|
        derived = OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA1, "secret", "salt")
        chained = hmac.digest(hmac.digest("secret".to_slice, "salt".to_slice), "data".to_slice)
        chained.should eq(OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA1, derived, "data"))
      end
    end
  end
end
