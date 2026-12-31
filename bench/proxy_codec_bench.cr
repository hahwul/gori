# Compare allocations and elapsed time for HTTP codecs, independent of the
# network and store. Build with crystal build --release bench/proxy_codec_bench.cr
# and run ./proxy_codec_bench [substring] to select a group.
require "../src/gori/error"
require "../src/gori/proxy/codec/body"
require "../src/gori/proxy/codec/content_decode"
require "../src/gori/proxy/h2/hpack"

include Gori::Proxy::Codec
include Gori::Proxy::H2

private def measure(label : String, n = 20_000, &) : Nil
  return unless label.includes?(ARGV.first? || "")
  20.times { yield }
  samples = Array.new(5) do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { n.times { yield } }
    {elapsed.total_nanoseconds / n, (GC.stats.total_bytes - before) / n}
  end
  printf "%-30s %10.1f ns/op %10.1f B/op\n", label, samples.map(&.[0]).sort![2], samples.map(&.[1]).sort![2]
end

request = ("GET /catalog?page=4 HTTP/1.1\r\nHost: example.org\r\nAccept: text/html\r\n" +
           "Accept-Encoding: gzip, br\r\nUser-Agent: Local client\r\nConnection: keep-alive\r\n\r\n").to_slice
response = ("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nTransfer-Encoding: chunked\r\n" +
            "Vary: Accept-Encoding\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n").to_slice
parsed = Http1.parse_response_head(response)
measure("h1 request line") { Http1.parse_request_line(request) }
measure("h1 request") { Http1.parse_request_head(request) }
measure("h1 response") { Http1.parse_response_head(response) }
measure("h1 framing") { Body.response_framing(parsed, "GET") }
measure("h1 lookup") do
  parsed.headers.get?("Content-Type")
  parsed.headers.has?("Content-Length")
  parsed.headers.lists?("Connection", "close")
end

sink = DiscardIO.new
scratch = Bytes.new(Body::BUFSIZE)
small = ("a" * 512).to_slice
chunks = (("200\r\n" + "a" * 512 + "\r\n") * 128 + "0\r\n\r\n").to_slice
measure("body empty", 2_000) { Body.stream(IO::Memory.new(small), sink, BodyFraming::Length, 0_i64, sink) }
measure("body small", 2_000) { Body.stream(IO::Memory.new(small), sink, BodyFraming::Length, 512_i64, sink) }
measure("body terminal", 2_000) { Body.stream(IO::Memory.new("0\r\n\r\n"), sink, BodyFraming::Chunked, 0_i64, sink) }
measure("body chunk stream", 1_000) { Body.stream(IO::Memory.new(chunks), sink, BodyFraming::Chunked, 0_i64, sink, scratch) }
measure("body first write", 1_000) { CaptureBuffer.new(scratch.size).write(scratch) }
measure("body sealed", 1_000) do
  buffer = CaptureBuffer.new(scratch.size, scratch.size.to_i64)
  buffer.write(scratch)
  buffer.to_slice
  buffer.write(small)
end
measure("decode codings") { ContentDecode.declared_codings(response) }
measure("decode complete", 1_000) { ContentDecode.chunked_complete?(chunks) }
measure("decode plain", 500) { ContentDecode.plain_chunked?(chunks) }
measure("decode preview", 1_000) { ContentDecode.decode_full(response, chunks, 1024) }

headers = [
  {":status", "200"}, {"content-type", "text/html"}, {"content-length", "4096"},
  {"vary", "accept-encoding"}, {"cache-control", "no-cache"}, {"server", "example"},
  {"content-language", "en"}, {"accept-ranges", "bytes"}, {"x-id", "abc123"},
]
encoder = HPACK::Encoder.new
decoder = HPACK::Decoder.new
block = encoder.encode(headers)
raise "HPACK round trip" unless decoder.decode(block) == headers
measure("h2 encode") { encoder.encode(headers) }
measure("h2 decode") { decoder.decode(block) }
measure("h2 new encoder") { HPACK::Encoder.new.encode(headers) }
binary = [{"x-data", "\xff" * 1024}]
measure("h2 raw literal", 2_000) { encoder.encode(binary) }
