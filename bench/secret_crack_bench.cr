# Candidates per second of the offline secret search behind the JWT KEY card, the Cookie tab's
# Crack, `gori run jwt|cookie --crack` and MCP `jwt_crack` / `cookie_crack`.
#
# The search shares one thread with the proxy and the UI, so the last line matters as much as the
# rate: the longest it kept another fiber waiting.
#
# Build: crystal build bench/secret_crack_bench.cr -o bin/secret_crack_bench --release
# Run:   bin/secret_crack_bench
require "../src/gori/error"
require "../src/gori/jwt"
require "../src/gori/cookie"

COUNT      = 300_000
CANDIDATES = Array.new(COUNT) { |i| "candidate-#{i &* 7919}" }
CLAIMS     = %({"sub":"user-1","iss":"https://idp.example.com","exp":1999999999,"role":"member"})
NOW        = 1_700_000_000_i64

# Best of three: the least disturbed run on a machine that is doing other things.
def rate(label : String, &) : Nil
  allocated = GC.stats.total_bytes
  best = (0...3).min_of do
    started = Time.instant
    yield
    (Time.instant - started).total_nanoseconds / COUNT
  end
  bytes = (GC.stats.total_bytes - allocated) // (3 * COUNT)
  puts "#{label.ljust(26)} #{best.round(0).to_i.to_s.rjust(6)} ns/candidate #{(1000 / best).round(2).to_s.rjust(7)} M/s #{bytes.to_s.rjust(5)} B/candidate"
end

jwt = Gori::Jwt.encode(%({"typ":"JWT"}), CLAIMS, "HS256", "not listed")
{"HS256", "HS512"}.each do |alg|
  token = Gori::Jwt.encode(%({"typ":"JWT"}), CLAIMS, alg, "not listed")
  rate("JWT #{alg}") { Gori::Jwt.crack(token, CANDIDATES) }
end
flask = Gori::Cookie::Flask.forge(CLAIMS, "not listed", NOW)
rate("Flask") { Gori::Cookie::Flask.crack(flask, CANDIDATES) }
rack = Gori::Cookie::Rack.forge(Base64.strict_encode(CLAIMS), "not listed")
rate("Rack") { Gori::Cookie::Rack.crack(rack, CANDIDATES) }
django = Gori::Cookie::Django.forge(CLAIMS, "not listed", NOW)
rate("Django") { Gori::Cookie::Django.crack(django, CANDIDATES) }

list = File.tempfile("gori-crack-bench", ".txt") { |f| CANDIDATES.each { |c| f.puts c } }
begin
  source = Gori::SecretCrack::Candidates.new([] of String, list.path)
  rate("JWT HS256, wordlist file") { Gori::Jwt.crack(jwt, source) }

  worst = 0.seconds
  done = false
  spawn do
    until done
      asked = Time.instant
      Fiber.yield
      worst = {worst, Time.instant - asked}.max
    end
  end
  Gori::Jwt.crack(jwt, source)
  done = true
  puts "longest wait for another fiber: #{worst.total_milliseconds.round(2)} ms"
ensure
  list.delete
end
