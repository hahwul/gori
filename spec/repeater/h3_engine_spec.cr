require "../spec_helper"
require "../support/h3_origin"

{% skip_file if flag?(:without_http3) %}

private alias H3Engine = Gori::Repeater::H3Engine
private alias Code = Gori::Proxy::H3::Code

private def h3_send(origin : H3Origin, request : String, *, timeout : Time::Span = 5.seconds,
                    preserve_field_case : Bool = false,
                    sse : Gori::Repeater::StreamBound? = nil) : Gori::Repeater::Result
  H3Engine.send(request.to_slice, scheme: "https", host: "127.0.0.1", port: origin.port,
    verify_upstream: false, sni: "localhost", timeout: timeout,
    preserve_field_case: preserve_field_case, sse: sse)
end

private def head_text(result : Gori::Repeater::Result) : String
  String.new(result.head)
end

describe Gori::Repeater::H3Engine do
  it "sends a GET over QUIC and reports the response as an HTTP/3 head" do
    H3Origin.open do |origin|
      origin.on do |request, stream|
        H3Origin.respond(stream, 200, {"content-type" => "text/plain", "x-path" => request.path}, "hello h3")
      end
      result = h3_send(origin, "GET /a?b=1 HTTP/1.1\r\nHost: target.example\r\nX-Probe: 1\r\n\r\n")
      result.error.should be_nil
      result.incomplete?.should be_false
      result.delivered?.should be_true
      head_text(result).should start_with("HTTP/3 200\r\n")
      head_text(result).should contain("x-path: /a?b=1\r\n")
      result.response.not_nil!.status.should eq(200)
      String.new(result.body.not_nil!).should eq("hello h3")

      seen = origin.requests.first
      seen.fields.first(4).should eq([{":method", "GET"}, {":path", "/a?b=1"},
                                      {":scheme", "https"}, {":authority", "target.example"}])
      seen["x-probe"].should eq("1")
      seen["host"].should be_nil
    end
  end

  it "sends a body as DATA and ends the stream" do
    H3Origin.open do |origin|
      origin.on { |request, stream| H3Origin.respond(stream, 201, body: "got #{request.body.size}") }
      body = "x" * 200_000
      result = h3_send(origin, "POST /upload HTTP/1.1\r\nHost: t.example\r\nContent-Length: #{body.size}\r\n\r\n#{body}")
      result.error.should be_nil
      result.response.not_nil!.status.should eq(201)
      String.new(result.body.not_nil!).should eq("got 200000")
      origin.requests.first.method.should eq("POST")
      origin.requests.first.body.size.should eq(200_000)
    end
  end

  it "says a request answered partway did not go out whole" do
    H3Origin.open do |origin|
      origin.raw do |stream|
        stream.read_event
        H3Origin.respond(stream, 413, body: "too large")
        stream.stream.stop(Code::NO_ERROR)
      end
      size = 4 * 1024 * 1024
      result = h3_send(origin, "POST /up HTTP/1.1\r\nHost: t.example\r\nContent-Length: #{size}\r\n\r\n#{"x" * size}")
      result.response.not_nil!.status.should eq(413)
      String.new(result.body.not_nil!).should eq("too large")
      error = result.error.not_nil!
      error.should contain("the origin answered before the request was fully sent")
      Gori::Repeater::SendError.kind(error).should eq("truncated_request")
    end
  end

  it "does not spend its timeout twice on an origin that stops taking the body" do
    H3Origin.open do |origin|
      origin.raw { |_stream| sleep 10.seconds }
      size = 4 * 1024 * 1024
      started = Time.instant
      result = h3_send(origin, "POST /up HTTP/1.1\r\nHost: t.example\r\nContent-Length: #{size}\r\n\r\n#{"x" * size}",
        timeout: 1500.milliseconds)
      (Time.instant - started).should be < 2600.milliseconds
      result.response.should be_nil
      result.delivered?.should be_false
      Gori::Repeater::SendError.kind(result.error).should eq("timeout")
    end
  end

  it "stops a handshake nobody answers as soon as the send is cancelled" do
    silent = UDPSocket.new
    silent.bind("127.0.0.1", 0)
    started = Time.instant
    result = H3Engine.send("GET / HTTP/1.1\r\nHost: t.example\r\n\r\n".to_slice, scheme: "https",
      host: "127.0.0.1", port: silent.local_address.port, verify_upstream: false, timeout: 5.seconds,
      cancel: -> { Time.instant - started > 100.milliseconds })
    (Time.instant - started).should be < 2.seconds
    result.error.not_nil!.should contain("cancelled")
  ensure
    silent.try(&.close)
  end

  it "reads a response body larger than the stream's flow-control window" do
    H3Origin.open do |origin|
      payload = Bytes.new(3 * 1024 * 1024) { |i| (i % 251).to_u8 }
      origin.on { |_request, stream| H3Origin.respond(stream, 200, body: payload) }
      result = h3_send(origin, "GET /big HTTP/1.1\r\nHost: t.example\r\n\r\n")
      result.error.should be_nil
      result.body.not_nil!.should eq(payload)
    end
  end

  it "keeps field-name case only when asked to" do
    H3Origin.open do |origin|
      h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\nX-MiXed: v\r\n\r\n")
      h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\nX-MiXed: v\r\n\r\n", preserve_field_case: true)
      origin.requests[0]["x-mixed"].should eq("v")
      origin.requests[1]["X-MiXed"].should eq("v")
    end
  end

  it "records trailers and marks them in the head" do
    H3Origin.open do |origin|
      origin.on do |_request, stream|
        H3Origin.respond(stream, 200, {"content-type" => "application/grpc"}, "data",
          trailers: [{"grpc-status", "0"}])
      end
      result = h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\n\r\n")
      result.error.should be_nil
      head_text(result).should contain("grpc-status: 0\r\n")
      head_text(result).should contain("#{Gori::Proxy::H2::HeadCodec::TRAILER_MARKER}: grpc-status\r\n")
    end
  end

  it "drops an interim response and reports the final one" do
    H3Origin.open do |origin|
      origin.on do |_request, stream|
        stream.write_headers([H3Origin::Field.new(":status", "103"), H3Origin::Field.new("link", "</a.css>; rel=preload")])
        H3Origin.respond(stream, 200, {"x-final" => "yes"}, "done")
      end
      result = h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\n\r\n")
      result.error.should be_nil
      head_text(result).should start_with("HTTP/3 200\r\n")
      head_text(result).should_not contain("link:")
      head_text(result).should contain("x-final: yes")
    end
  end

  it "reports an interim response that arrives AFTER the final one instead of obeying it" do
    H3Origin.open do |origin|
      origin.on do |_request, stream|
        stream.write_headers([H3Origin::Field.new(":status", "200"), H3Origin::Field.new("x-real", "1")])
        stream.write_headers([H3Origin::Field.new(":status", "103"), H3Origin::Field.new("link", "</x>")])
        stream.write_data("body".to_slice)
        stream.finish
      end
      result = h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\n\r\n")
      head_text(result).should start_with("HTTP/3 200\r\n")
      head_text(result).should contain("x-real: 1")
      head_text(result).should_not contain("link:")
      result.error.not_nil!.should contain("interim 103 response after the final one")
      String.new(result.body.not_nil!).should eq("body")
    end
  end

  it "keeps the response's own status when a trailer section restates one" do
    H3Origin.open do |origin|
      origin.on do |_request, stream|
        stream.write_headers([H3Origin::Field.new(":status", "200")])
        stream.write_data("body".to_slice)
        stream.write_headers([H3Origin::Field.new(":status", "500"), H3Origin::Field.new("x-t", "1")])
        stream.finish
      end
      result = h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\n\r\n")
      result.response.not_nil!.status.should eq(200)
      result.error.not_nil!.should contain(":status")
      result.error.not_nil!.should contain("RFC 9114 §4.1.2")
    end
  end

  it "stops reading a response whose trailer sections decode past the ceiling" do
    H3Origin.open do |origin|
      origin.on do |_, stream|
        stream.write_headers([H3Origin::Field.new(":status", "200")])
        section = Array.new(30) { H3Origin::Field.new("x", "A" * 30_000) }
        40.times { stream.write_headers(section) }
        stream.finish
      end
      result = h3_send(origin, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
      result.error.to_s.should contain(Gori::Repeater::H2Engine::FieldBudget::REASON)
      result.head.size.should be < Gori::Repeater::H2Engine::FieldBudget::LIMIT + 2 * 1024 * 1024
    end
  end

  it "names the error code of a stream the origin reset before answering" do
    H3Origin.open do |origin|
      origin.raw(&.abort(Code::INTERNAL_ERROR))
      result = h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\n\r\n")
      result.response.should be_nil
      result.error.not_nil!.should contain("no h3 response from 127.0.0.1:#{origin.port}")
      result.error.not_nil!.should contain("H3_INTERNAL_ERROR")
      result.delivered?.should be_true
    end
  end

  it "reads H3_REQUEST_REJECTED as a request the origin did not process" do
    H3Origin.open do |origin|
      origin.raw(&.abort(Code::REQUEST_REJECTED))
      result = h3_send(origin, "POST /pay HTTP/1.1\r\nHost: t.example\r\nContent-Length: 1\r\n\r\nx")
      result.response.should be_nil
      result.error.not_nil!.should contain("H3_REQUEST_REJECTED")
      result.delivered?.should be_false
    end
  end

  it "keeps a response the origin cut short, and says so" do
    H3Origin.open do |origin|
      origin.on do |_request, stream|
        stream.write_headers([H3Origin::Field.new(":status", "200"), H3Origin::Field.new("content-length", "100")])
        stream.write_data("partial".to_slice)
        stream.stream.drain(2.seconds)
        stream.stream.reset(Code::INTERNAL_ERROR)
      end
      result = h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\n\r\n")
      result.response.not_nil!.status.should eq(200)
      result.incomplete?.should be_true
      result.error.not_nil!.should contain("h3 response cut short")
    end
  end

  it "times out on an origin that never answers, within the caller's timeout" do
    H3Origin.open do |origin|
      origin.on { |_request, _stream| nil }
      started = Time.instant
      result = h3_send(origin, "GET /slow HTTP/1.1\r\nHost: t.example\r\n\r\n", timeout: 400.milliseconds)
      (Time.instant - started).should be < 3.seconds
      result.response.should be_nil
      result.timed_out?.should be_true
      result.error.not_nil!.should contain("sent no final response before the timeout")
    end
  end

  # Each wait on its own is short, so only a deadline over all of them ends the read.
  {
    "empty DATA frames"        => Bytes[0, 0],
    "a HEADERS frame's bytes"  => Bytes[1, 0x40, 0xc8],
    "an unknown frame's bytes" => Bytes[0x21, 0x40, 0xc8],
  }.each do |what, first|
    it "holds the timeout while the origin drips #{what}" do
      H3Origin.open do |origin|
        origin.raw do |stream|
          stream.write_headers([H3Origin::Field.new(":status", "200")])
          stream.write_raw(first)
          100.times do
            sleep 50.milliseconds
            stream.write_raw(Bytes[0, 0])
          end
        rescue IO::Error
          # gori gave the stream up, as it should
        end
        started = Time.instant
        result = h3_send(origin, "GET / HTTP/1.1\r\nHost: t.example\r\n\r\n", timeout: 500.milliseconds)
        (Time.instant - started).should be < 3.seconds
        result.timed_out?.should be_true
        result.response.try(&.status).should eq(200)

        started = Time.instant
        race = H3Engine.single_packet(Array.new(2) { "GET / HTTP/1.1\r\nHost: t.example\r\n\r\n".to_slice },
          scheme: "https", host: "127.0.0.1", port: origin.port, verify_upstream: false,
          sni: "localhost", timeout: 500.milliseconds)
        (Time.instant - started).should be < 3.seconds
        race.all?(&.timed_out?).should be_true
      end
    end
  end

  # Every byte is here before the read starts, so nothing in it waits: only `TimeSlice` can let
  # another fiber in.
  it "lets other fibers run while it skips a flood of empty DATA frames" do
    H3Origin.open do |origin|
      flood = Bytes.new(1_000_000) # type 0, length 0: 500,000 empty DATA frames
      origin.raw do |stream|
        stream.write_raw(flood)
        stream.finish
      end
      conn, _ = H3Engine.dial("127.0.0.1", origin.port, false, "localhost", 5.seconds, nil, nil)
      conn = conn.not_nil!
      request = conn.h3.open_request(5.seconds)
      request.write_headers([H3Origin::Field.new(":method", "GET")])
      request.finish
      until request.stream.buffered == flood.size
        sleep 5.milliseconds
      end
      other_ran = false
      spawn { other_ran = true }
      request.read_event.should be_nil
      other_ran.should be_true
      conn.close
    end
  end

  it "stops an event stream at its bound and keeps the events read" do
    H3Origin.open do |origin|
      origin.on do |_request, stream|
        stream.write_headers([H3Origin::Field.new(":status", "200"), H3Origin::Field.new("content-type", "text/event-stream")])
        20.times do |i|
          stream.write_data("data: #{i}\n\n".to_slice)
          sleep 5.milliseconds
        end
      end
      bound = Gori::Repeater::StreamBound.new(3, 5.seconds)
      result = h3_send(origin, "GET /events HTTP/1.1\r\nHost: t.example\r\n\r\n", sse: bound)
      result.bounded.should eq("events")
      String.new(result.body.not_nil!).should eq("data: 0\n\ndata: 1\n\ndata: 2\n\n")
      result.incomplete?.should be_true
    end
  end

  it "says there is no HTTP/3 when nothing listens on the UDP port" do
    dead = UDPSocket.new
    dead.bind("127.0.0.1", 0)
    port = dead.local_address.port
    dead.close
    started = Time.instant
    result = H3Engine.send("GET / HTTP/1.1\r\nHost: t.example\r\n\r\n".to_slice, scheme: "https",
      host: "127.0.0.1", port: port, verify_upstream: false, timeout: 3.seconds)
    (Time.instant - started).should be < 3.seconds
    result.response.should be_nil
    result.delivered?.should be_false
    result.error.not_nil!.should contain("no HTTP/3 at 127.0.0.1:#{port}")
    result.error.not_nil!.should contain("HTTP/2 or HTTP/1.1")
  end

  it "refuses http:// before dialing: HTTP/3 has no cleartext form" do
    result = H3Engine.send("GET / HTTP/1.1\r\nHost: t.example\r\n\r\n".to_slice, scheme: "http",
      host: "127.0.0.1", port: 9, verify_upstream: false)
    result.error.not_nil!.should contain("HTTP/3 needs https")
  end

  it "reports a certificate it cannot verify as a certificate failure" do
    H3Origin.open do |origin|
      result = H3Engine.send("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".to_slice, scheme: "https",
        host: "127.0.0.1", port: origin.port, verify_upstream: true, sni: "localhost", timeout: 3.seconds)
      result.response.should be_nil
      result.error.not_nil!.should contain("certificate")
      origin.requests.should be_empty
    end
  end

  it "rewords HTTP/2's refusals for the transport that is refusing" do
    result = H3Engine.send("GET / HTTP/1.1\r\nHost: t.example\r\nX: a\nb\r\n\r\n".to_slice,
      scheme: "https", host: "127.0.0.1", port: 9, verify_upstream: false)
    message = result.error.not_nil!
    message.should contain("cannot send over h3")
    message.should contain("RFC 9114 §4.2")
    message.should_not contain("h2")
    message.should_not contain("HTTP/2")
    message.should end_with("Send it from the Repeater as an exact field list, or over HTTP/1.1.")
  end

  describe ".send_fields" do
    it "sends the exact field list, in order, with nothing added" do
      H3Origin.open do |origin|
        fields = [{":method", "GET"}, {":path", "/x"}, {":scheme", "https"}, {":authority", "a.example"},
                  {":authority", "b.example"}, {"X-Dup", "1"}, {"X-Dup", "2"}]
        result = H3Engine.send_fields(fields, nil, scheme: "https", host: "127.0.0.1",
          port: origin.port, verify_upstream: false, sni: "localhost", timeout: 5.seconds)
        result.error.should be_nil
        origin.requests.first.fields.should eq(fields)
      end
    end
  end

  describe ".encoded_request" do
    it "projects the fields that will be encoded as an HTTP/3 head" do
      text = "POST /x HTTP/1.1\r\nHost: a.example\r\nContent-Type: text/plain\r\n\r\nhi"
      encoded = String.new(H3Engine.encoded_request(text.to_slice, scheme: "https", host: "a.example", port: 443))
      encoded.should eq("POST /x HTTP/3\r\nHost: a.example\r\ncontent-type: text/plain\r\n\r\nhi")
    end
  end

  describe ".field_scope_line" do
    it "builds the gate's request line from :method and :path" do
      line = H3Engine.field_scope_line([{":method", "PUT"}, {":path", "/a?b"}])
      String.new(line).should eq("PUT /a?b HTTP/3\r\n\r\n")
      split = H3Engine.field_scope_line([{":method", "GET /allowed"}, {":path", "/admin"}])
      Gori::Proxy::Codec::Http1.request_target_line(split).should eq("/admin")
    end
  end

  describe ".single_packet" do
    it "delivers every member and returns each response" do
      H3Origin.open do |origin|
        origin.on { |request, stream| H3Origin.respond(stream, 200, body: request.path) }
        wires = (0...12).map { |i| "POST /race/#{i} HTTP/1.1\r\nHost: t.example\r\nContent-Length: 3\r\n\r\nabc".to_slice }
        results = H3Engine.single_packet(wires, scheme: "https", host: "127.0.0.1", port: origin.port,
          verify_upstream: false, sni: "localhost", timeout: 5.seconds)
        results.size.should eq(12)
        results.each_with_index do |result, i|
          result.error.should be_nil
          String.new(result.body.not_nil!).should eq("/race/#{i}")
        end
        origin.connections.should eq(1)
        origin.requests.size.should eq(12)
        origin.requests.all? { |r| String.new(r.body) == "abc" }.should be_true
        spread = origin.requests.max_of(&.arrived) - origin.requests.min_of(&.arrived)
        spread.should be < 50.milliseconds
      end
    end

    it "holds a bodyless member back too, by the last byte of its HEADERS frame" do
      H3Origin.open do |origin|
        origin.on { |request, stream| H3Origin.respond(stream, 200, body: request.path) }
        wires = (0...3).map { |i| "GET /g/#{i} HTTP/1.1\r\nHost: t.example\r\n\r\n".to_slice }
        results = H3Engine.single_packet(wires, scheme: "https", host: "127.0.0.1", port: origin.port,
          verify_upstream: false, sni: "localhost", timeout: 5.seconds)
        results.map { |r| String.new(r.body.not_nil!) }.should eq(["/g/0", "/g/1", "/g/2"])
      end
    end

    it "carries a Fuzzer race on one connection" do
      H3Origin.open do |origin|
        origin.on { |request, stream| H3Origin.respond(stream, 200, body: request.path) }
        sender = Gori::Fuzz::Sender.new(Gori::Fuzz::Origin.new("https", "127.0.0.1", origin.port),
          ungated_outbound, http2: false, http3: true, verify: false, sni: "localhost", timeout: 5.seconds)
        req = "POST /race HTTP/1.1\r\nHost: t.example\r\nContent-Length: 3\r\n\r\nabc".to_slice
        jobs = Array.new(8) { |i| Gori::Fuzz::Job.new(i.to_i64, [] of String, nil, req) }
        sender.send_race(jobs).map(&.error).should eq(Array(String?).new(8) { nil })
        origin.connections.should eq(1)
        origin.requests.size.should eq(8)
      end
    end

    it "refuses a race that has fewer than two sendable members" do
      H3Origin.open do |origin|
        wires = ["GET /ok HTTP/1.1\r\nHost: t.example\r\n\r\n".to_slice,
                 "GET /bad HTTP/1.1\r\nHost: t.example\r\nX: a\nb\r\n\r\n".to_slice]
        results = H3Engine.single_packet(wires, scheme: "https", host: "127.0.0.1", port: origin.port,
          verify_upstream: false, sni: "localhost", timeout: 3.seconds)
        results[0].error.not_nil!.should start_with(Gori::Repeater::Engine::RACE_UNDERFILLED)
        results[1].error.not_nil!.should start_with("race: ")
        sleep 50.milliseconds
        origin.requests.should be_empty
      end
    end
  end
end
