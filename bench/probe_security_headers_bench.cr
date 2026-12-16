# SecurityHeaders HSTS max-age parser micro-benchmark. It compares the old permissive PCRE with
# the exact, duplicate-aware byte parser.
#
# Build: crystal build bench/probe_security_headers_bench.cr -o bin/probe_security_headers_bench --release
# Run:   bin/probe_security_headers_bench
require "benchmark"
require "../src/gori"

OLD_HSTS_MAX_AGE_BENCH = /max-age\s*=\s*"?(\d+)/

private def old_hsts_max_age(value : String) : Int64?
  match = value.scrub.downcase.match(OLD_HSTS_MAX_AGE_BENCH)
  return nil if match.nil?
  match[1].to_i64?
end

HSTS_BENCH = "max-age=31536000; includeSubDomains; preload"

puts "SecurityHeaders HSTS max-age parser bench:"

Benchmark.ips do |x|
  x.report("OLD: permissive PCRE") { old_hsts_max_age(HSTS_BENCH) }
  x.report("NEW: exact byte parser") { Gori::Probe::Passive::SecurityHeaders.hsts_max_age(HSTS_BENCH) }
end
