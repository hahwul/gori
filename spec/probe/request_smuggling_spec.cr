require "../spec_helper"
require "socket"

private alias P = Gori::Probe
private alias F = Gori::Fuzz
private alias S = Gori::Store
private alias Codec = Gori::Proxy::Codec

private alias Frame = Gori::Proxy::H2::Frame
private alias HPACK = Gori::Proxy::H2::HPACK

private UNSAFE     = P::Active::Options.new(allow_unsafe: true)
private AGGRESSIVE = P::Active::Options.new(allow_unsafe: true, aggressive: true)

# A captured HTTP/1.1 POST flow whose RESPONSE head carries a front-end fingerprint (so the
# rule's front-end pre-filter passes). Built directly (no store) so the tests assert on the
# rule alone. `resp_head` lets a test drop the front-end hint to exercise the pre-filter.
private def frontended_detail(host : String = "acme.test", port : Int32 = 443, scheme : String = "https",
                              http_version : String = "HTTP/1.1",
                              resp_head : String = "HTTP/1.1 200 OK\r\nVia: 1.1 varnish\r\nContent-Type: text/html\r\n\r\n") : S::FlowDetail
  target = "/app"
  head = "POST #{target} HTTP/1.1\r\nHost: #{host}\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n"
  row = S::FlowRow.new(
    1_i64, 1_i64, scheme, "POST", host, port, target,
    200, 100_i64, S::FlowState::Complete, 11_i64, 1_i64, "text/html")
  S::FlowDetail.new(row, http_version, head.to_slice, "{}".to_slice,
    resp_head.to_slice, "<html></html>".to_slice)
end

# An ORDINARY cleartext-h2 origin with no front end: it answers each stream when the stream
# ends, whatever `content-length` or `transfer-encoding` field the request carried. Records the
# decoded field list of every request. A connection that opens with other bytes than the h2
# preface is recorded as `:h1` and closed, so an example fails at once when a probe arrives as
# text. One that closes without writing is a discarded dial and is not recorded.
private class OrdinaryH2Origin
  getter transports = [] of Symbol
  getter requests = [] of Array({String, String})

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while conn = @server.accept?
        spawn { serve(conn) }
      end
    end
  end

  def port : Int32
    @server.local_address.port
  end

  def close : Nil
    @server.close rescue nil
  end

  private def serve(conn : TCPSocket) : Nil
    conn.read_timeout = 5.seconds
    first = Bytes.new(Frame::PREFACE.size)
    return if (read = conn.read(first)) == 0
    unless first[0, read] == Frame::PREFACE[0, read] && conn.read_fully?(first[read..])
      @transports << :h1
      return
    end
    @transports << :h2
    conn.write(Frame::Header.new(Frame::Type::Settings.value, 0_u8, 0_u32, Bytes.empty).to_bytes)
    conn.flush
    dec = HPACK::Decoder.new
    block = IO::Memory.new
    while f = Frame.read(conn)
      case f.frame_type
      when Frame::Type::Headers, Frame::Type::Continuation
        block.write(f.payload)
        if f.end_headers?
          @requests << dec.decode(block.to_slice).map { |(n, v)| {n, v} }
          block.clear
        end
        answer(conn, f.stream_id) if f.end_stream?
      when Frame::Type::Data
        answer(conn, f.stream_id) if f.end_stream?
      else
        # SETTINGS / WINDOW_UPDATE / PING from the client
      end
    end
  rescue
    # the client closed the connection, or the origin was closed under the read
  ensure
    conn.close rescue nil
  end

  private def answer(conn : TCPSocket, stream_id : UInt32) : Nil
    head = HPACK::Encoder.new.encode([{":status", "200"}])
    conn.write(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, stream_id, head).to_bytes)
    conn.write(Frame::Header.new(Frame::Type::Data.value, Frame::END_STREAM, stream_id, "ok".to_slice).to_bytes)
    conn.flush
  end
end

# request_framing over the HEAD of a crafted request (mirrors the rule's own off-wire guard).
private def framing_raises?(req : Bytes) : Bool
  s = String.new(req)
  i = s.index("\r\n\r\n")
  head = i ? req[0, i + 4] : req
  Codec::Body.request_framing(Codec::Http1.parse_request_head(head))
  false
rescue Gori::Error
  true
rescue
  false
end

private def obfuscated?(req : Bytes) : Bool
  s = String.new(req)
  i = s.index("\r\n\r\n")
  head = i ? req[0, i + 4] : req
  Codec::Http1.obfuscated_header?(head)
end

# ── synthetic Repeater::Result builders for the pure verdict layer ──────────────────────
private def r_fast(us : Int64 = 50_000_i64) : Gori::Repeater::Result
  Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, Bytes.empty, nil, us)
end

private def r_hung(us : Int64 = 8_000_000_i64) : Gori::Repeater::Result
  # A read that timed out on a blocked tier: errored, and far slower than the baseline.
  Gori::Repeater::Result.new(Bytes.new(0), nil, nil, us, "read timed out")
end

private def r_timed_out(us : Int64 = 8_000_000_i64) : Gori::Repeater::Result
  Gori::Repeater::Result.new(Bytes.new(0), nil, nil, us, nil, false, timed_out: true)
end

private def r_ok_complete(body : String = "ok") : Gori::Repeater::Result
  r_answer("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n", body)
end

private def r_status(status : Int32, body : String = "no") : Gori::Repeater::Result
  r_answer("HTTP/1.1 #{status} X\r\nContent-Length: #{body.bytesize}\r\n\r\n", body)
end

# A complete answer as the engine returns it: the parsed head too, which says whether the
# connection outlived it.
private def r_answer(head : String, body : String) : Gori::Repeater::Result
  Gori::Repeater::Result.new(head.to_slice, body.to_slice, Codec::Http1.parse_response_head(head.to_slice), 100_000_i64)
end

private def r_incomplete : Gori::Repeater::Result
  Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n".to_slice, nil, nil, 100_000_i64, nil, true)
end

private def r_error(msg : String = "boom") : Gori::Repeater::Result
  Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 100_000_i64, msg)
end

private def r_reflects_canary : Gori::Repeater::Result
  body = "you asked for gori-smuggle-deadbeef"
  head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n"
  Gori::Repeater::Result.new(head.to_slice, body.to_slice, nil, 100_000_i64)
end

# A full timing-layer result list: two fast baselines followed by the FIVE h1 variants' probe
# pairs (each `pair` is a {a, b} tuple), then an optional differential {smuggle, benign}. The two
# Expect pairs default to fast (a conformant server answers the complete POST promptly).
private def results_for(clte : {Gori::Repeater::Result, Gori::Repeater::Result},
                        tecl : {Gori::Repeater::Result, Gori::Repeater::Result},
                        tete : {Gori::Repeater::Result, Gori::Repeater::Result},
                        expect : {Gori::Repeater::Result, Gori::Repeater::Result} = {r_fast, r_fast},
                        expect_obf : {Gori::Repeater::Result, Gori::Repeater::Result} = {r_fast, r_fast},
                        expect_control : Gori::Repeater::Result = r_fast,
                        twin : Gori::Repeater::Result = r_fast,
                        tete_twin : Gori::Repeater::Result = r_fast,
                        baseline : Gori::Repeater::Result = r_fast,
                        baseline2 : Gori::Repeater::Result = r_fast,
                        diff : {Gori::Repeater::Result, Gori::Repeater::Result}? = nil,
                        home : Gori::Repeater::Result = r_ok_complete,
                        canary : Gori::Repeater::Result = r_status(404)) : Array(Gori::Repeater::Result)
  # The no-Expect control sits at [12], right after the five variants' probe pairs, and the twins at
  # [13],[14]. With a differential, `/` and a canary path on their own land at [15],[16], the CL.TE
  # pair at [17],[18] and an appended CL.0 pair at [19],[20].
  out = [baseline, baseline2, clte[0], clte[1], tecl[0], tecl[1], tete[0], tete[1],
         expect[0], expect[1], expect_obf[0], expect_obf[1], expect_control, twin, tete_twin]
  if d = diff
    out << home << canary << d[0] << d[1]
  end
  out
end

# The h2 timing layout: two fast baselines then the two downgrade variants' probe pairs. No
# differential pipeline over h2 (a same-socket smuggle needs h1 keep-alive).
private def h2_results(h2cl : {Gori::Repeater::Result, Gori::Repeater::Result},
                       h2te : {Gori::Repeater::Result, Gori::Repeater::Result},
                       baseline : Gori::Repeater::Result = r_fast,
                       baseline2 : Gori::Repeater::Result = r_fast,
                       twins : {Gori::Repeater::Result, Gori::Repeater::Result} = {r_fast, r_fast}) : Array(Gori::Repeater::Result)
  [baseline, baseline2, h2cl[0], h2cl[1], h2te[0], h2te[1], twins[0], twins[1]]
end

# A recording backend: captures the wire bytes of every `send` (the injected-backend path in
# Active.analyze routes pipeline members through the DEFAULT send_pipeline → per-member `send`).
private class RecordingBackend < F::Backend
  getter origin : F::Origin
  getter wire = [] of String

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    send(bytes, nil)
  end

  def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Gori::Repeater::Result
    @wire << String.new(bytes)
    body = "{}"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, body.to_slice, nil, 40_000_i64)
  end
end

describe Gori::Probe::Active::RequestSmuggling do
  rule = P::Active::RequestSmuggling.new

  # ─────────────────────────────────────────────────────────────────────────────
  # LAYER 1 — Craft (pure): the crafted bytes trip gori's own codec exactly as the
  # technique requires, with the exact chunk shapes the timing signal depends on.
  # ─────────────────────────────────────────────────────────────────────────────
  describe "craft" do
    it "builds a benign baseline, 5×2 timing probes, the Expect control and the twins" do
      plan = rule.plan(frontended_detail, UNSAFE).not_nil!
      # baseline (plan.request) is a benign CL:0 POST — framing is NOT ambiguous.
      framing_raises?(plan.request).should be_false
      String.new(plan.request).should contain("Content-Length: 0")
      # followups = [baseline2, clte×2, tecl×2, tete×2, expect×2, expect_obf×2, expect_control, twin×2]
      plan.followups.size.should eq(14)
      plan.followups[12..].each do |twin|
        # The same headers, and complete whichever of them counts.
        framing_raises?(twin).should be_true
        String.new(twin).should contain("Content-Length: 5\r\n")
        String.new(twin).should end_with("\r\n\r\n0\r\n\r\n")
      end
      obfuscated?(plan.followups[12]).should be_false
      obfuscated?(plan.followups[13]).should be_true
      # The control is the Expect probe MINUS the Expect header: same complete POST.
      ctl = String.new(plan.followups[11])
      ctl.should contain("Content-Length: 1")
      ctl.should end_with("\r\n\r\nX")
      ctl.should_not contain("Expect")
    end

    it "makes the Expect probes COMPLETE (not framing-rejected) and Expect-bearing" do
      plan = rule.plan(frontended_detail, UNSAFE).not_nil!
      expect = plan.followups[7]
      s = String.new(expect)
      s.should contain("Content-Length: 1")
      s.should contain("Expect: 100-continue")
      s.should end_with("\r\n\r\nX") # the full one-byte body is present
      # A clean, complete POST — gori sends it VERBATIM, it is NOT a framing reject like CL.TE.
      framing_raises?(expect).should be_false
      obfuscated?(expect).should be_false

      expect_obf = plan.followups[9]
      obf = String.new(expect_obf)
      obf.should contain("Expect: y 100-continue") # unrecognised expectation, un-normalised
      obf.should contain("Content-Length: 1")
      framing_raises?(expect_obf).should be_false
    end

    it "makes the CL.TE probe raise the CL+TE rejection with a lone incomplete chunk" do
      plan = rule.plan(frontended_detail, UNSAFE).not_nil!
      clte = plan.followups[1]
      s = String.new(clte)
      s.should contain("Content-Length: 6")
      s.should contain("Transfer-Encoding: chunked")
      # One 1-byte chunk and NO terminating 0-chunk inside the length, then an invalid chunk that
      # answers for a server reading the socket by Transfer-Encoding.
      s.should end_with("\r\n\r\n1\r\nZ\r\nQ\r\n\r\n")
      framing_raises?(clte).should be_true
    end

    it "makes the TE.CL probe raise the CL+TE rejection with a short CL and a bare terminator" do
      plan = rule.plan(frontended_detail, UNSAFE).not_nil!
      tecl = plan.followups[3]
      s = String.new(tecl)
      s.should contain("Content-Length: 6") # one greater than the terminating chunk
      s.should end_with("\r\n\r\n0\r\n\r\nX")
      framing_raises?(tecl).should be_true
    end

    it "makes the TE.TE probe obfuscated AND framing-rejected (space before the colon)" do
      plan = rule.plan(frontended_detail, UNSAFE).not_nil!
      tete = plan.followups[5]
      String.new(tete).should contain("Transfer-Encoding : chunked")
      obfuscated?(tete).should be_true
      framing_raises?(tete).should be_true
    end

    it "arms the differential pipeline (CL.TE + CL.0, self-attributed canaries) ONLY under aggressive+unsafe" do
      # Plain unsafe: timing only, no pipeline, no probe_timeout.
      plan = rule.plan(frontended_detail, UNSAFE).not_nil!
      plan.pipeline.should be_empty
      plan.probe_timeout.should be_nil
      plan.followups.none? { |f| String.new(f).starts_with?("GET ") }.should be_true

      # Aggressive+unsafe: [CL.TE smuggle+canary, benign GET /, CL.0 smuggle+canary, benign GET /].
      aplan = rule.plan(frontended_detail, AGGRESSIVE).not_nil!
      aplan.pipeline.size.should eq(4)
      String.new(aplan.pipeline[0]).should contain("gori-smuggle-") # CL.TE smuggle canary
      String.new(aplan.pipeline[0]).should contain("Transfer-Encoding: chunked")
      # The open last line swallows the follow-up's request line; a CRLF here would make that a
      # header line with no colon, which a strict back-end refuses.
      String.new(aplan.pipeline[0]).should end_with("X-Gori-Smuggle: 1")
      String.new(aplan.pipeline[1]).should start_with("GET /?gori-cb=")
      # What the follow-up and the smuggled path answer on their own, each off the shared socket.
      String.new(aplan.followups[-2]).should start_with("GET /?gori-cb=")
      # A key of its own each, so no cache files the wrong answer under `/`.
      [aplan.followups[-2], aplan.pipeline[1], aplan.pipeline[3]].uniq.size.should eq(3)
      String.new(aplan.followups[-1]).should start_with("GET /gori-smuggle-")
      (aplan.followups.size + 1).should eq(P::Active::RequestSmuggling::DIFF_SMUGGLE_IDX)
      # CL.0 smuggle: a plain Content-Length POST whose body IS a self-contained GET /canary —
      # NO Transfer-Encoding (the desync is behavioural, not a framing conflict).
      s = String.new(aplan.pipeline[2])
      s.should contain("gori-smuggle-")
      s.should_not contain("Transfer-Encoding")
      s.should contain("Content-Length:")
      String.new(aplan.pipeline[3]).should start_with("GET /?gori-cb=")
      aplan.probe_timeout.should_not be_nil
    end

    it "sends a complete (codec-accepted) CL.0 smuggle whose OWN response can come back clean" do
      # CL.0 carries no CL+TE conflict, so gori's codec does NOT reject it (unlike CL.TE/TE.CL) —
      # the smuggled GET is read as the POST body by a conformant server, so the socket survives.
      aplan = rule.plan(frontended_detail, AGGRESSIVE).not_nil!
      framing_raises?(aplan.pipeline[2]).should be_false
      obfuscated?(aplan.pipeline[2]).should be_false
    end

    it "offers H2.CL / H2.TE downgrade probes on an HTTP/2 flow (and NOT the h1 CL/TE set)" do
      plan = rule.plan(frontended_detail(http_version: "HTTP/2"), UNSAFE).not_nil!
      # baseline2 + H2.CL×2 + H2.TE×2 + the complete twin of each = 7 followups; no differential pipeline over h2.
      plan.followups.size.should eq(7)
      plan.pipeline.should be_empty
      # H2.CL: a Content-Length (6) LARGER than the 1-byte body.
      h2cl = String.new(plan.followups[1])
      h2cl.should contain("Content-Length: 6")
      h2cl.should end_with("\r\n\r\nZ")
      # H2.TE: a Transfer-Encoding with an incomplete chunk body.
      h2te = String.new(plan.followups[3])
      h2te.should contain("Transfer-Encoding: chunked")
      h2te.should contain("1\r\nZ\r\n")
      # The twins have the same header and leave nothing open.
      plan.followups.last(2).map { |r| String.new(r).partition("\r\n\r\n")[2] }.should eq(["Z", "1\r\nZ\r\n0\r\n\r\n"])
      String.new(plan.followups[5]).should contain("Content-Length: 1\r\n")
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Pre-filter + dedup equivalence
  # ─────────────────────────────────────────────────────────────────────────────
  describe "pre-filter" do
    it "declines without allow_unsafe (synthetic POST bodies)" do
      rule.plan(frontended_detail, P::Active::Options::DEFAULT).should be_nil
      rule.dedup_key(frontended_detail, P::Active::Options::DEFAULT).should be_nil
    end

    it "probes an HTTP/2 flow with the downgrade set (no longer declined)" do
      # The h1 CL/TE ambiguity does not exist on an h2 wire, but the h2→h1 DOWNGRADE desync does —
      # an h2 flow is now probed with H2.CL / H2.TE instead of being skipped.
      rule.plan(frontended_detail(http_version: "HTTP/2"), UNSAFE).should_not be_nil
      # Still gated on allow_unsafe (synthetic POST bodies) and a front-end fingerprint.
      rule.plan(frontended_detail(http_version: "HTTP/2"), P::Active::Options::DEFAULT).should be_nil
      h2_plain = frontended_detail(http_version: "HTTP/2", resp_head: "HTTP/1.1 200 OK\r\n\r\n")
      rule.plan(h2_plain, UNSAFE).should be_nil
    end

    it "keys an h2 surface distinctly from the h1 one (ALPN can serve both)" do
      h1 = rule.dedup_key(frontended_detail, UNSAFE).not_nil!
      h2 = rule.dedup_key(frontended_detail(http_version: "HTTP/2"), UNSAFE).not_nil!
      h1.should contain("|h1")
      h2.should contain("|h2")
      h1.should_not eq(h2)
    end

    it "declines when no front-end fingerprint is present in the response head" do
      plain = frontended_detail(resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n")
      rule.plan(plain, UNSAFE).should be_nil
    end

    it "fires the pre-filter on a Server: cloudflare hint too" do
      cf = frontended_detail(resp_head: "HTTP/1.1 200 OK\r\nServer: cloudflare\r\n\r\n")
      rule.plan(cf, UNSAFE).should_not be_nil
    end

    it "knows the front ends that name themselves in a header of their own" do
      ["X-Azure-Ref: 0abc", "X-Iinfo: 1-2-3", "X-CDN: Imperva", "X-Vercel-Id: icn1::x", "X-Kong-Upstream-Latency: 3",
       "X-Akamai-Transformed: 9", "Set-Cookie: AWSALB=x; Path=/", "Server: openresty", "Server: Vercel"].each do |line|
        rule.plan(frontended_detail(resp_head: "HTTP/1.1 200 OK\r\n#{line}\r\n\r\n"), UNSAFE).should_not be_nil, line
      end
      rule.plan(frontended_detail(resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: sid=awsalb\r\n\r\n"), UNSAFE).should be_nil
    end

    it "writes an IPv6 host in its brackets" do
      plan = rule.plan(frontended_detail(host: "::1", port: 8443), UNSAFE).not_nil!
      String.new(plan.request).should contain("\r\nHost: [::1]:8443\r\n")
    end

    it "keeps dedup_key byte-identical to plan's, and tags |aggr when the differential is armed" do
      rule.dedup_key(frontended_detail, UNSAFE).should eq(rule.plan(frontended_detail, UNSAFE).not_nil!.dedup_key)
      rule.dedup_key(frontended_detail, AGGRESSIVE).should eq(rule.plan(frontended_detail, AGGRESSIVE).not_nil!.dedup_key)
      rule.dedup_key(frontended_detail, UNSAFE).not_nil!.should_not contain("aggr")
      rule.dedup_key(frontended_detail, AGGRESSIVE).not_nil!.should contain("aggr")
    end

    it "dedup_key is nil in EXACTLY the cases plan is (equivalence invariant, incl. gated-out)" do
      cases = [
        {frontended_detail, UNSAFE},                                       # eligible
        {frontended_detail, AGGRESSIVE},                                   # eligible + armed
        {frontended_detail, P::Active::Options::DEFAULT},                  # no allow_unsafe
        {frontended_detail(http_version: "HTTP/2"), UNSAFE},               # h2 (eligible: downgrade set)
        {frontended_detail(resp_head: "HTTP/1.1 200 OK\r\n\r\n"), UNSAFE}, # no front-end hint
      ]
      cases.each do |(d, o)|
        rule.dedup_key(d, o).should eq(rule.plan(d, o).try(&.dedup_key))
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # LAYER 3 — Verdict (pure, synthetic Results).
  # ─────────────────────────────────────────────────────────────────────────────
  describe "verdict" do
    detail = frontended_detail
    plan = rule.plan(detail, AGGRESSIVE).not_nil!

    it "fires High for a variant whose BOTH timing probes hung against a fast baseline" do
      res = results_for(clte: {r_hung, r_hung}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast})
      dets = rule.detections_all(plan, res, detail)
      dets.size.should eq(1)
      dets[0].code.should eq("request_smuggling_clte")
      dets[0].severity.should eq(S::Severity::High)
      dets[0].evidence.not_nil!.should contain("2/2")
    end

    it "also fires on a timed_out (not just errored) probe pair" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_timed_out, r_timed_out}, tete: {r_fast, r_fast})
      dets = rule.detections_all(plan, res, detail)
      dets.map(&.code).should eq(["request_smuggling_tecl"])
    end

    it "fires nothing when no probe hung (fast+fast everywhere)" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast})
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "DECLINES a variant on jitter (only one of its two probes hung)" do
      res = results_for(clte: {r_hung, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast})
      rule.detections_all(plan, res, detail).should be_empty
    end

    # A filter that drops whatever carries both framing headers.
    it "DECLINES a hang that a complete request with the same headers shows too" do
      hung = {r_hung, r_hung}
      fast = {r_fast, r_fast}
      rule.detections_all(plan, results_for(clte: hung, tecl: hung, tete: fast, twin: r_hung), detail).should be_empty
      rule.detections_all(plan, results_for(clte: fast, tecl: fast, tete: hung, tete_twin: r_timed_out), detail).should be_empty
      # Each speaks for its own spelling.
      res = results_for(clte: hung, tecl: fast, tete: hung, twin: r_hung)
      rule.detections_all(plan, res, detail).map(&.code).should eq(["request_smuggling_tete"])
      # One that was not answered in full shows nothing.
      rule.detections_all(plan, results_for(clte: hung, tecl: fast, tete: fast, twin: r_error), detail).should be_empty
    end

    it "sends the second probe of a pair and the controls only after a hang" do
      fast = {r_fast, r_fast}
      quiet = rule.plan(detail, UNSAFE).not_nil!
      sent = ->(of : P::Active::Plan, res : Array(Gori::Repeater::Result)) {
        (0...res.size).select { |i| i == 0 || !rule.needless?(of, res[0, i], detail) }
      }
      sent.call(quiet, results_for(clte: fast, tecl: fast, tete: fast)).should eq([0, 1, 2, 4, 6, 8, 10])
      sent.call(quiet, results_for(clte: fast, tecl: {r_hung, r_hung}, tete: {r_hung, r_fast})).should eq([0, 1, 2, 4, 5, 6, 7, 8, 10, 13])
      sent.call(quiet, results_for(clte: fast, tecl: fast, tete: {r_hung, r_hung}, expect_obf: {r_hung, r_hung}))
        .should eq([0, 1, 2, 4, 6, 7, 8, 10, 11, 12, 14])
      # The differential reads both answers to CL.TE.
      sent.call(plan, results_for(clte: fast, tecl: fast, tete: fast)).should eq([0, 1, 2, 3, 4, 6, 8, 10])
      slow = r_fast(2_000_000_i64)
      rule.stop_after?(quiet, [slow, slow]).should be_true
      rule.stop_after?(plan, [slow, slow]).should be_false
      rule.stop_after?(quiet, [r_fast, r_fast]).should be_false
      sent.call(plan, results_for(clte: fast, tecl: fast, tete: fast, baseline: slow, baseline2: slow, diff: fast)[0, 17]).should eq([0, 1])
    end

    # ── 0.CL-by-Expect (timing lead; complete body, so a conformant single server is fast) ────────
    it "fires the Expect lead High when BOTH its probes hung against a fast baseline" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        expect: {r_hung, r_hung})
      dets = rule.detections_all(plan, res, detail)
      dets.map(&.code).should eq(["request_smuggling_expect"])
      dets[0].severity.should eq(S::Severity::High)
      dets[0].evidence.not_nil!.should contain("2/2")
    end

    it "fires the obfuscated-Expect lead on a timed_out probe pair" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        expect_obf: {r_timed_out, r_timed_out})
      rule.detections_all(plan, res, detail).map(&.code).should eq(["request_smuggling_expect_obf"])
    end

    it "does NOT fire Expect when the complete POST answers fast (conformant server, or a 100-continue it skipped)" do
      # A conformant single server has every byte: it answers fast whether it sent an interim
      # 100 Continue (skipped by the reader) or ignored the Expect header. Fast ⇒ no desync lead.
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        expect: {r_fast, r_fast}, expect_obf: {r_fast, r_fast})
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "DECLINES the Expect lead on jitter (only one of its two probes hung)" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        expect: {r_hung, r_fast})
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "DECLINES the Expect lead when the no-Expect CONTROL also hung (slow body-bearing POST, not a desync)" do
      # Both Expect probes hung, but so did the identical POST without Expect — so the hang is the
      # target being slow on a body-bearing POST to `/`, not the Expect header. No finding.
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        expect: {r_hung, r_hung}, expect_obf: {r_hung, r_hung}, expect_control: r_hung)
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "DECLINES the Expect lead when the control errored or came back incomplete (no usable anchor)" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        expect: {r_hung, r_hung}, expect_control: r_error)
      rule.detections_all(plan, res, detail).should be_empty
      res2 = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        expect: {r_hung, r_hung}, expect_control: r_incomplete)
      rule.detections_all(plan, res2, detail).should be_empty
    end

    it "keeps the Expect lead High and UNconfirmed even when the CL.TE differential confirms" do
      # A confirmed CL.TE poison is said on the CL.TE finding only: the Expect lead is a
      # different class: it must stay High and its evidence must NOT claim a differential it never ran.
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        expect: {r_hung, r_hung}, diff: {r_ok_complete, r_reflects_canary})
      dets = rule.detections_all(plan, res, detail)
      expect_det = dets.find { |d| d.code == "request_smuggling_expect" }.not_nil!
      expect_det.severity.should eq(S::Severity::High)
      expect_det.evidence.not_nil!.should_not contain("differential confirmed")
      # The CL.TE leg still confirms on its own, proving the two did not merge.
      dets.find { |d| d.code == "request_smuggling_clte" }.not_nil!.evidence.not_nil!.should contain("differential confirmed")
    end

    it "DECLINES the whole flow on a slow/unstable baseline (a hang is not attributable)" do
      slow = r_fast(2_000_000_i64) # 2s > BASE_FAST
      res = results_for(clte: {r_hung, r_hung}, tecl: {r_hung, r_hung}, tete: {r_hung, r_hung},
        baseline: slow, baseline2: slow)
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "DECLINES when a baseline failed to send (no anchor for the timing test)" do
      res = results_for(clte: {r_hung, r_hung}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        baseline2: r_error)
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "says so when the differential confirm fires, and stays High: one connection is our own" do
      res = results_for(clte: {r_hung, r_hung}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, r_incomplete})
      dets = rule.detections_all(plan, res, detail)
      dets.size.should eq(1)
      dets[0].severity.should eq(S::Severity::High)
      dets[0].evidence.not_nil!.should end_with("differential confirmed on one connection")
    end

    it "confirms via a follow-up that gets the smuggled path's answer" do
      fast = {r_fast, r_fast}
      ev = ->(home : Gori::Repeater::Result, canary : Gori::Repeater::Result, benign : Gori::Repeater::Result) do
        res = results_for(clte: fast, tecl: fast, tete: fast, home: home, canary: canary,
          diff: {r_ok_complete, benign}) << r_ok_complete << home
        rule.detections_all(plan, res, detail).map(&.evidence)
      end
      ok = r_ok_complete
      missing = r_status(404)
      ev.call(ok, missing, missing).should eq(
        ["CL.TE: CL + TE:chunked; differential confirmed — follow-up got the smuggled path's 404, not 200"])
      # Neither answer: a rate limit or an overloaded origin.
      ev.call(ok, missing, r_status(429)).should be_empty
      ev.call(ok, missing, r_status(503)).should be_empty
      # A site that answers both alike shows nothing, and neither does a control that failed.
      ev.call(missing, missing, missing).should be_empty
      ev.call(r_error, missing, missing).should be_empty
      ev.call(ok, r_timed_out, missing).should be_empty
      ev.call(ok, missing, ok).should be_empty
    end

    it "confirms via a benign follow-up that REFLECTS the smuggled canary" do
      res = results_for(clte: {r_hung, r_hung}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, r_reflects_canary})
      dets = rule.detections_all(plan, res, detail)
      dets[0].evidence.not_nil!.should contain("differential confirmed")
    end

    # What RFC 9112 §6.1 asks for: refuse the ambiguous request and close. `send_pipeline` writes
    # the follow-up into that socket anyway, so it fails on every such server.
    it "does NOT confirm when the origin closed the connection after the smuggle" do
      closing = r_answer("HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 3\r\n\r\n", "bad")
      http10 = r_answer("HTTP/1.0 400 Bad Request\r\nContent-Length: 3\r\n\r\n", "bad")
      to_eof = r_answer("HTTP/1.1 400 Bad Request\r\n\r\n", "bad")
      dead = r_error("no response from acme.test:443")
      [closing, http10, to_eof].each do |smuggle|
        res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
          diff: {smuggle, dead}) << smuggle << dead
        rule.detections_all(plan, res, detail).should be_empty
      end
      # Closed without announcing it: the answer promised keep-alive, the follow-up got no byte.
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, dead}) << r_ok_complete << dead
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "states only what the differential observed" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, r_timed_out}) << r_ok_complete << r_incomplete
      ev = rule.detections_all(plan, res, detail).to_h { |d| {d.code, d.evidence.not_nil!} }
      ev["request_smuggling_clte"].should contain("follow-up got no answer")
      ev["request_smuggling_clte"].should_not contain("hung")
      ev["request_smuggling_cl0"].should contain("follow-up was cut short")
      ev.values.each(&.should_not contain("canary"))
    end

    it "does NOT count a differential confirm when the smuggle itself errored (follow-up was skipped)" do
      # smuggle errored ⇒ send_pipeline retired the socket ⇒ benign is a 'skipped' Result whose
      # error says nothing about a poison. Timing still fires, unconfirmed.
      res = results_for(clte: {r_hung, r_hung}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_error, r_error("skipped — the connection closed earlier in the group")})
      dets = rule.detections_all(plan, res, detail)
      dets.size.should eq(1)
      dets[0].evidence.not_nil!.should_not contain("differential")
    end

    it "never confirms on a differential leg gori framed off a bare-LF head" do
      # The smuggle's head ended on `\n\n`, so gori framed it by the lenient reading: an odd
      # benign response behind it may be gori's own misframe, not a poisoned back-end.
      lf_smuggle = Gori::Repeater::Result.new("HTTP/1.1 200 OK\nContent-Length: 2\n\n".to_slice,
        "ok".to_slice, nil, 100_000_i64, lf_framed: true)
      res = results_for(clte: {r_hung, r_hung}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {lf_smuggle, r_incomplete})
      dets = rule.detections_all(plan, res, detail)
      dets.size.should eq(1)
      dets[0].evidence.not_nil!.should_not contain("differential")
      lf_benign = Gori::Repeater::Result.new("HTTP/1.1 200 OK\n\n".to_slice, nil, nil, 100_000_i64,
        nil, true, lf_framed: true)
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, lf_benign})
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "emits a clte finding when the CL.TE differential confirms but no timing variant pinned" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, r_reflects_canary})
      dets = rule.detections_all(plan, res, detail)
      dets.map(&.code).should eq(["request_smuggling_clte"])
      dets[0].severity.should eq(S::Severity::High)
    end

    # nginx before 1.21.1 alone: it reads CL+TE by Transfer-Encoding and keeps the connection, so
    # the bytes behind the `0`-chunk are a pipelined request of ours.
    it "does NOT confirm CL.TE when the server on the socket read the chunks itself" do
      refused = r_answer("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n", "")
      { {refused, refused}, {r_error, r_error} }.each do |pair|
        res = results_for(clte: pair, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast}, diff: {r_ok_complete, r_reflects_canary})
        rule.detections_all(plan, res, detail).should be_empty
      end
      # One of the two is jitter, and a server that refuses every POST says nothing about chunks.
      res = results_for(clte: {refused, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast}, diff: {r_ok_complete, r_reflects_canary})
      rule.detections_all(plan, res, detail).size.should eq(1)
      res = results_for(clte: {refused, refused}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast}, diff: {r_ok_complete, r_reflects_canary},
        baseline: refused, baseline2: refused)
      rule.detections_all(plan, res, detail).size.should eq(1)
    end

    # ── CL.0 (differential-only) ──────────────────────────────
    it "fires CL.0 when its differential confirms (benign reflects the CL.0 canary)" do
      # CL.TE leg clean, CL.0 leg confirmed.
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, r_ok_complete}) << r_ok_complete << r_reflects_canary
      dets = rule.detections_all(plan, res, detail)
      dets.map(&.code).should eq(["request_smuggling_cl0"])
      dets[0].severity.should eq(S::Severity::High)
      dets[0].evidence.not_nil!.should contain("differential confirmed")
    end

    it "does NOT fire CL.0 when its smuggle itself errored (follow-up was skipped)" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, r_ok_complete}) << r_error << r_error("skipped")
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "does NOT fire CL.0 on a clean follow-up (no poison, no false positive)" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, r_ok_complete}) << r_ok_complete << r_ok_complete
      rule.detections_all(plan, res, detail).should be_empty
    end

    it "reports CL.TE and CL.0 independently when BOTH differential legs confirm" do
      res = results_for(clte: {r_fast, r_fast}, tecl: {r_fast, r_fast}, tete: {r_fast, r_fast},
        diff: {r_ok_complete, r_reflects_canary}) << r_ok_complete << r_reflects_canary
      rule.detections_all(plan, res, detail).map(&.code).sort!.should eq(
        ["request_smuggling_cl0", "request_smuggling_clte"])
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # LAYER 3b — H2.CL / H2.TE verdict (h2 flow, timing-only, no differential).
  # ─────────────────────────────────────────────────────────────────────────────
  describe "h2 downgrade verdict" do
    h2_detail = frontended_detail(http_version: "HTTP/2")
    h2_plan = rule.plan(h2_detail, AGGRESSIVE).not_nil!

    it "fires H2.CL (High) when both its probes hang against a fast baseline" do
      dets = rule.detections_all(h2_plan, h2_results(h2cl: {r_hung, r_hung}, h2te: {r_fast, r_fast}), h2_detail)
      dets.map(&.code).should eq(["request_smuggling_h2cl"])
      dets[0].severity.should eq(S::Severity::High)
    end

    it "fires H2.TE (High) on a timed_out probe pair" do
      dets = rule.detections_all(h2_plan, h2_results(h2cl: {r_fast, r_fast}, h2te: {r_timed_out, r_timed_out}), h2_detail)
      dets.map(&.code).should eq(["request_smuggling_h2te"])
    end

    it "fires nothing when the h2 origin answers fast (pure h2 ignores the smuggled header)" do
      rule.detections_all(h2_plan, h2_results(h2cl: {r_fast, r_fast}, h2te: {r_fast, r_fast}), h2_detail).should be_empty
    end

    it "DECLINES an h2 variant on jitter (only one of its two probes hung)" do
      rule.detections_all(h2_plan, h2_results(h2cl: {r_hung, r_fast}, h2te: {r_fast, r_fast}), h2_detail).should be_empty
    end

    # An edge that is slow to answer any request with such a header.
    it "DECLINES where the complete request hangs as well" do
      both = h2_results(h2cl: {r_hung, r_hung}, h2te: {r_hung, r_hung}, twins: {r_hung, r_fast})
      rule.detections_all(h2_plan, both, h2_detail).map(&.code).should eq(["request_smuggling_h2te"])
      rule.detections_all(h2_plan, both.first(6), h2_detail).should be_empty
      # And they go out only behind a pair that hung.
      quiet = h2_results(h2cl: {r_fast, Gori::Probe::Active::Evidence::UNSENT}, h2te: {r_hung, r_hung})
      rule.needless?(h2_plan, quiet.first(6), h2_detail).should be_true
      rule.needless?(h2_plan, quiet.first(7), h2_detail).should be_false
    end

    it "never emits an h1 code on an h2 flow" do
      dets = rule.detections_all(h2_plan, h2_results(h2cl: {r_hung, r_hung}, h2te: {r_hung, r_hung}), h2_detail)
      dets.map(&.code).sort!.should eq(["request_smuggling_h2cl", "request_smuggling_h2te"])
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # LAYER 2 — Seam: the pipeline lands on ONE socket in order; group refusal;
  # both send loops route the pipeline.
  # ─────────────────────────────────────────────────────────────────────────────
  describe "seam" do
    it "Sender#send_pipeline sends the whole group on ONE socket, in order" do
      # A keep-alive origin tagging every response with its connection id; identical ids prove
      # one shared socket (mirrors spec/repeater/repeater_spec.cr's send_pipeline harness).
      origin = TCPServer.new("127.0.0.1", 0)
      port = origin.local_address.port
      spawn do
        cid = 0
        while conn = origin.accept?
          cid += 1
          id = cid
          begin
            while head = Codec::Http1.read_head(conn)
              path = String.new(head).split(' ')[1]? || "?"
              body = "c#{id}#{path}"
              conn << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
              conn.flush
            end
          rescue
          ensure
            conn.close rescue nil
          end
        end
      end

      sender = F::Sender.new(F::Origin.new("http", "127.0.0.1", port), ungated_outbound, false, false)
      reqs = ["GET /a HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice,
              "GET /b HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice]
      results = sender.send_pipeline(reqs)
      results.size.should eq(2)
      results.all?(&.ok?).should be_true
      String.new(results[0].body.not_nil!).should eq("c1/a")
      String.new(results[1].body.not_nil!).should eq("c1/b") # SAME c1 → one connection, in order
    ensure
      origin.try &.close
    end

    it "Sender#send_pipeline refuses the WHOLE group when any member is out of scope" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("exclude", "host", "blocked.test")
        sender = F::Sender.new(F::Origin.new("https", "blocked.test", 443),
          Gori::Outbound.interactive(scope), false, false)
        reqs = ["GET /a HTTP/1.1\r\nHost: blocked.test\r\n\r\n".to_slice,
                "GET /b HTTP/1.1\r\nHost: blocked.test\r\n\r\n".to_slice]
        results = sender.send_pipeline(reqs)
        results.size.should eq(2)
        results.all? { |r| !r.ok? }.should be_true # every member refused (group refusal)
        sender.blocked.should be > 0_i64
      end
    end

    it "the Backend DEFAULT send_pipeline delegates to per-member send" do
      backend = RecordingBackend.new(F::Origin.new("http", "127.0.0.1", 80))
      reqs = ["GET /x HTTP/1.1\r\n\r\n".to_slice, "GET /y HTTP/1.1\r\n\r\n".to_slice]
      backend.send_pipeline(reqs).size.should eq(2)
      backend.wire.size.should eq(2) # one `send` per member
    end

    it "Active.analyze routes the pipeline to the wire when the rule is ENABLED (default-off flip)" do
      backend = RecordingBackend.new(F::Origin.new("https", "acme.test", 443))
      # request_smuggling is default-OFF, so its id PRESENT in the disabled set means ENABLED.
      P::Active.analyze(frontended_detail, outbound: ungated_outbound, overrides: nil, backend: backend,
        opts: AGGRESSIVE, disabled: Set{"request_smuggling"})
      # The differential smuggle (canary) and a CL.TE timing probe both reached the wire.
      backend.wire.any?(&.includes?("gori-smuggle-")).should be_true
      backend.wire.any?(&.includes?("Transfer-Encoding: chunked")).should be_true
    end

    it "Active.analyze sends NO smuggling probe when the rule is default-off (empty disabled set)" do
      backend = RecordingBackend.new(F::Origin.new("https", "acme.test", 443))
      P::Active.analyze(frontended_detail, outbound: ungated_outbound, overrides: nil, backend: backend,
        opts: AGGRESSIVE) # disabled defaults to empty ⇒ default-off rule stays off
      backend.wire.none?(&.includes?("gori-smuggle-")).should be_true
    end

    it "the Analyzer loop (the TUI twin) runs the rule and its timing probes reach a real socket" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.port
      seen = [] of String
      spawn do
        while sock = server.accept?
          begin
            head = Codec::Http1.read_head(sock)
            seen << (head ? String.new(head) : "")
            sock << "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sock.flush
          rescue
          ensure
            sock.close rescue nil
          end
        end
      end

      begin
        with_store do |store|
          scope = Gori::Scope.load(store)
          scope.add("include", "host", "127.0.0.1")
          # Enable the default-off rule for this project (presence ⇒ enabled).
          store.set_probe_disabled_rules(Set{"request_smuggling"})
          detail = frontended_detail(host: "127.0.0.1", port: port, scheme: "http")
          a = P::Analyzer.new(store, scope, Channel(S::FlowEvent).new(1), P::Mode::Active, false)
          a.start
          a.run_active_now(detail, allow_unsafe: true)
          # request_smuggling runs LAST in the RULES list, so wait for its marker specifically
          # (not a bare count) — poll to a deadline without a bare receive (PR #555 idiom).
          deadline = Time.instant + 12.seconds
          until seen.any?(&.includes?("Transfer-Encoding: chunked")) || Time.instant > deadline
            sleep 20.milliseconds
          end
          a.stop
        end
        seen.should_not be_empty
        # A CL.TE / TE.CL timing probe (Transfer-Encoding: chunked) reached the socket through
        # the analyzer's own send loop — proving execute_active runs request_smuggling end-to-end.
        seen.any?(&.includes?("Transfer-Encoding: chunked")).should be_true
      ensure
        server.close
      end
    end

    # A flow captured over HTTP/3 gets the field-framed H2.CL / H2.TE crafts. The live loop
    # used to send them as HTTP/1.1 text, where ANY server waits for the six bytes
    # `Content-Length: 6` declares and for the chunk terminator, so both repeats timed out
    # against a fast baseline and the rule reported two High desync leads on an origin with
    # no front end at all. `http://` so the replay takes the cleartext-h2 fallback a build
    # without QUIC also takes, and a loopback origin can serve it.
    it "the Analyzer loop sends an HTTP/3 flow's H2.CL / H2.TE crafts as fields, and an ordinary origin yields no lead" do
      origin = OrdinaryH2Origin.new
      begin
        with_store do |store|
          scope = Gori::Scope.load(store)
          scope.add("include", "host", "127.0.0.1")
          # This rule alone: present ⇒ enabled for the default-off rule, disabled for the rest.
          only = Set{"request_smuggling"}
          P::Active::RULES.each { |r| only << r.info.id unless P.rule_disabled?(r.info.id, Set(String).new) }
          store.set_probe_disabled_rules(only)
          detail = frontended_detail(host: "127.0.0.1", port: origin.port, scheme: "http", http_version: "HTTP/3")
          a = P::Analyzer.new(store, scope, Channel(S::FlowEvent).new(1), P::Mode::Active, false)
          a.start
          a.run_active_now(detail, allow_unsafe: true, notify: Gori::Miner::NotifyMode::WhenFound)
          event = receive_within(a.events, 30, "the manual scan to finish")
          a.stop

          origin.transports.should_not contain(:h1)
          fields = origin.requests.flatten
          fields.should contain({"content-length", "6"})
          fields.should contain({"transfer-encoding", "chunked"})
          # "no issues", not an IssueEvent, and sent for every notify mode: the surface decides.
          event.as(P::CompleteEvent).notify.when_found?.should be_true
          event.as(P::CompleteEvent).message.should contain("no issues")
          store.probe_issues.select(&.code.starts_with?("request_smuggling")).should be_empty
        end
      ensure
        origin.close
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # C3 — default-off wiring (the flip lives in Probe.rule_disabled?/set_rule_enabled).
  # ─────────────────────────────────────────────────────────────────────────────
  describe "default-off wiring" do
    it "treats request_smuggling as DISABLED on a fresh project (empty set)" do
      empty = Set(String).new
      P.rule_disabled?("request_smuggling", empty).should be_true
      P.rule_enabled?("request_smuggling", empty).should be_false
      # An ordinary rule is unaffected — enabled on a fresh project.
      P.rule_enabled?("reflected_param", empty).should be_true
    end

    it "enabling a default-off rule stores its id PRESENT; disabling removes it" do
      s = Set(String).new
      P.set_rule_enabled(s, "request_smuggling", true)
      s.includes?("request_smuggling").should be_true
      P.rule_enabled?("request_smuggling", s).should be_true
      P.set_rule_enabled(s, "request_smuggling", false)
      s.includes?("request_smuggling").should be_false
      P.rule_enabled?("request_smuggling", s).should be_false
    end

    it "an ordinary rule keeps the historic sense (present ⇒ disabled)" do
      s = Set(String).new
      P.set_rule_enabled(s, "reflected_param", false)
      s.includes?("reflected_param").should be_true
      P.rule_enabled?("reflected_param", s).should be_false
    end

    it "the Rules catalog shows request_smuggling disabled by default" do
      with_store do |store|
        entry = P::RuleCatalog.load(store).find { |e| e.id == "request_smuggling" }.not_nil!
        entry.enabled.should be_false
        entry.kind.should eq("active")
      end
    end
  end
end

# This rule's timing verdict rests on every probe being measured the same way, and its plan
# says so: "Two INDEPENDENT repeats of each variant's timing probe (fresh connection each)".
# That used to be free, because Probe Active dialled per send. It now runs on a keep-alive
# sender, and what keeps the premise true is that `ConnPool` REFUSES to park a socket that
# carried an ambiguous framing — which is precisely what a CL.TE / TE.CL / TE.TE probe is.
#
# So the coupling is real but implicit: loosen `reusable_request?` and this rule silently
# starts comparing a pooled probe against a dialled baseline, with no test failing. Pinned
# here, next to the rule that depends on it, rather than only in the pool's own specs.
describe "RequestSmuggling probes vs the keep-alive pool" do
  it "never lets a timing probe share a connection" do
    hdr = "h.test"
    clte = ("POST / HTTP/1.1\r\nHost: #{hdr}\r\nContent-Length: 6\r\n" \
            "Transfer-Encoding: chunked\r\n\r\n1\r\nZ\r\n").to_slice
    tecl = ("POST / HTTP/1.1\r\nHost: #{hdr}\r\nContent-Length: 6\r\n" \
            "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n").to_slice
    tete = ("POST / HTTP/1.1\r\nHost: #{hdr}\r\nContent-Length: 6\r\n" \
            "Transfer-Encoding: chunked\r\nTransfer-Encoding: identity\r\n\r\n1\r\nZ\r\n").to_slice

    Gori::Repeater::ConnPool.reusable_request?(clte).should be_false
    Gori::Repeater::ConnPool.reusable_request?(tecl).should be_false
    Gori::Repeater::ConnPool.reusable_request?(tete).should be_false
  end

  it "does pool the benign baseline, which is why the two baselines are NOT interchangeable" do
    # `stable_baseline` takes the SLOWER of the two so a fast fluke cannot lower the bar. The
    # first is a cold dial and the second rides the socket it parked, so the second is
    # systematically the faster one and `max` is effectively the first. The anchor stays
    # comparable to the probes (both cold), but the twin no longer independently measures the
    # same thing — read the note above `stable_baseline` before leaning on it.
    hdr = "h.test"
    benign = "POST / HTTP/1.1\r\nHost: #{hdr}\r\nContent-Length: 0\r\n\r\n".to_slice
    Gori::Repeater::ConnPool.reusable_request?(benign).should be_true
  end
end
