require "socket"
require "uri"
require "openssl/hmac"
require "digest/sha256"

# A loopback origin that VERIFIES AWS Signature Version 4 on what it received (#2298), over
# HTTP/1.1 and cleartext HTTP/2 on one port. It answers 200 naming the access key when the
# signature holds and 403 with the reason when it does not.
#
# It shares no code with `Gori::AwsSigv4`: the canonical request is rebuilt here with the stdlib's
# URI and Digest, from the `SignedHeaders` the request itself names, the way a service does it.
class SigV4Origin
  private alias H2Frame = Gori::Proxy::H2::Frame

  record Seen, version : String, method : String, target : String,
    fields : Array({String, String}), body : Bytes, head : Bytes, verdict : String do
    def header(name : String) : String?
      fields.find(&.[0].==(name)).try(&.[1])
    end
  end

  # The documentation's example credentials, and a second pair for a second identity.
  KEYS = {"AKIDEXAMPLE" => "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
          "AKIDSECOND"  => "second/EXAMPLE+secret"}

  getter port : Int32
  getter seen = [] of Seen
  getter connections = 0
  # Header lines added to every answer, and the status a verified request gets.
  property extra = ""
  property status = 200

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn do
      while conn = @server.accept?
        @connections += 1
        spawn_with(conn) { |c| serve(c) }
      end
    end
  end

  def close : Nil
    @server.close rescue nil
  end

  def verdicts : Array(String)
    seen.map(&.verdict)
  end

  private def serve(conn : TCPSocket) : Nil
    conn.read_timeout = 5.seconds
    conn.peek[0, 3]? == "PRI".to_slice ? serve_h2(conn) : serve_h1(conn)
  rescue
  ensure
    conn.close rescue nil
  end

  private def serve_h1(conn : TCPSocket) : Nil
    while head = Gori::Proxy::Codec::Http1.read_head(conn)
      lines = String.new(head).split("\r\n")
      method, _, rest = lines[0].partition(' ')
      target, _, version = rest.rpartition(' ') # a raw space in the target is the operator's
      fields = lines[1..].reject(&.empty?).map { |l| n, _, v = l.partition(':'); {n.downcase, v} }
      body = if fields.any? { |(n, v)| n == "transfer-encoding" && v.includes?("chunked") }
               read_chunks(conn)
             else
               size = fields.find(&.[0].==("content-length")).try(&.[1].strip.to_i) || 0
               Bytes.new(size).tap { |b| conn.read_fully(b) }
             end
      verdict = record(version, method, target, fields, body, head)
      ok = verdict.starts_with?("ok")
      conn << "HTTP/1.1 " << (ok ? "#{@status} OK" : "403 Forbidden") << "\r\n" << @extra
      conn << "Content-Length: " << verdict.bytesize << "\r\n\r\n" << verdict
      conn.flush
    end
  end

  private def read_chunks(conn : TCPSocket) : Bytes
    io = IO::Memory.new
    while (size = conn.gets("\r\n", chomp: true).not_nil!.to_i(16)) > 0
      IO.copy(conn, io, size)
      conn.gets("\r\n")
    end
    conn.gets("\r\n")
    io.to_slice
  end

  private def serve_h2(conn : TCPSocket) : Nil
    H2Frame.read_preface(conn)
    conn.write(H2Frame::Header.new(H2Frame::Type::Settings.value, 0_u8, 0_u32, Bytes.empty).to_bytes)
    conn.flush
    enc = Gori::Proxy::H2::HPACK::Encoder.new
    dec = Gori::Proxy::H2::HPACK::Decoder.new
    open = {} of UInt32 => {Array({String, String}), IO::Memory}
    while f = H2Frame.read(conn)
      case f.frame_type
      when H2Frame::Type::Headers
        open[f.stream_id] = {dec.decode(f.payload).map { |h| {h[0], h[1]} }, IO::Memory.new}
      when H2Frame::Type::Data
        open[f.stream_id]?.try(&.[1].write(f.payload))
      else next
      end
      next unless f.end_stream? && (message = open.delete(f.stream_id))
      fields, body = message
      pseudo = fields.select(&.[0].starts_with?(':')).to_h
      plain = [{"host", pseudo[":authority"]}] + fields.reject(&.[0].starts_with?(':'))
      # RFC 9113 §8.2.1: an upper-case field name is malformed.
      verdict = plain.any? { |(n, _)| n != n.downcase } ? "malformed: upper-case field name" : nil
      verdict = record("HTTP/2", pseudo[":method"], pseudo[":path"], plain, body.to_slice, Bytes.empty, verdict)
      block = enc.encode([{":status", verdict.starts_with?("ok") ? @status.to_s : "403"}])
      conn.write(H2Frame::Header.new(H2Frame::Type::Headers.value, H2Frame::END_HEADERS, f.stream_id, block).to_bytes)
      conn.write(H2Frame::Header.new(H2Frame::Type::Data.value, H2Frame::END_STREAM, f.stream_id, verdict.to_slice).to_bytes)
      conn.flush
    end
  end

  private def record(version, method, target, fields, body, head, verdict = nil) : String
    verdict ||= verify(method, target, fields, body)
    @seen << Seen.new(version, method, target, fields, body.dup, head.dup, verdict)
    verdict
  end

  private def verify(method : String, target : String, fields : Array({String, String}), body : Bytes) : String
    auth = fields.select(&.[0].==("authorization"))
    return "no single Authorization (#{auth.size})" unless auth.size == 1
    m = auth[0][1].strip.match(/\AAWS4-HMAC-SHA256 Credential=([^\/]+)\/(\d{8})\/([^\/]+)\/([^\/]+)\/aws4_request, SignedHeaders=([^,]+), Signature=([0-9a-f]{64})\z/)
    return "unreadable Authorization" unless m
    _, akid, day, region, service, signed, given = m.to_a.map(&.not_nil!)
    secret = KEYS[akid]? || return "unknown access key"
    stamp = one(fields, "x-amz-date") || return "no x-amz-date"
    hash = Digest::SHA256.hexdigest(body)
    declared = one(fields, "x-amz-content-sha256")
    names = signed.split(';')
    if why = broken_rule(fields, names, day, stamp, service, hash, declared)
      return why
    end

    headers = names.join { |name| "#{name}:#{fields.select(&.[0].==(name)).join(',', &.[1].strip.gsub(/[ \t]+/, ' '))}\n" }
    canonical = "#{method}\n#{canonical_target(target, service)}\n#{headers}\n#{signed}\n#{declared || hash}"
    text = "AWS4-HMAC-SHA256\n#{stamp}\n#{day}/#{region}/#{service}/aws4_request\n#{Digest::SHA256.hexdigest(canonical)}"
    key = [day, region, service, "aws4_request"].reduce("AWS4#{secret}".to_slice) { |k, part| OpenSSL::HMAC.digest(:sha256, k, part) }
    OpenSSL::HMAC.hexdigest(:sha256, key, text) == given ? "ok #{akid} #{region} #{service}" : "signature mismatch"
  end

  # What a service checks before it compares signatures, or nil.
  private def broken_rule(fields, names, day, stamp, service, hash, declared) : String?
    return "stale or misdated" unless stamp.starts_with?(day) &&
                                      (Time.utc - Time.parse_utc(stamp, "%Y%m%dT%H%M%SZ")).abs < 5.minutes
    return "host is not signed" unless names.includes?("host")
    present = fields.map(&.[0])
    loose = present.find { |n| n.starts_with?("x-amz-") && !names.includes?(n) }
    return "#{loose} is not signed" if loose
    return "a signed header is missing" unless (names - present).empty?
    return "x-amz-content-sha256 is required" if service == "s3" && declared.nil?
    "payload hash mismatch" unless declared.nil? || declared.in?(hash, "UNSIGNED-PAYLOAD")
  end

  private def canonical_target(target : String, service : String) : String
    path, _, query = target.partition('?')
    path = service == "s3" ? path.split('/').join('/') { |part| strict(part) } : URI.encode_path(Path.posix(path).normalize.to_s + (path.size > 1 && path.ends_with?('/') ? "/" : ""))
    query = query.split('&', remove_empty: true).map do |pair|
      k, _, v = pair.partition('=')
      "#{strict(k)}=#{strict(v)}"
    end
    "#{path}\n#{query.sort!.join('&')}"
  end

  private def one(fields, name) : String?
    values = fields.select(&.[0].==(name))
    values.size == 1 ? values[0][1].strip : nil
  end

  private def strict(text : String) : String
    URI.encode_www_form(URI.decode_www_form(text), space_to_plus: false)
  end
end

# The credentials of `SigV4Origin::KEYS` as env vars, for the block.
def with_aws_env(extra = [] of {String, String}, &)
  previous = Gori::Settings.project_env_vars
  Gori::Settings.project_env_vars = [
    {"AWS_KEY", "AKIDEXAMPLE"}, {"AWS_SECRET", SigV4Origin::KEYS["AKIDEXAMPLE"]},
    {"AWS_KEY2", "AKIDSECOND"}, {"AWS_SECRET2", SigV4Origin::KEYS["AKIDSECOND"]},
  ] + extra
  yield
ensure
  Gori::Settings.project_env_vars = previous if previous
end

def aws_signer(spec : String = "access=AWS_KEY secret=AWS_SECRET region=us-east-1 service=execute-api") : Gori::SlotSigner
  Gori::SlotSigner.parse("aws-sigv4 #{spec}").as(Gori::SlotSigner)
end

# `slot` as the active send context of a scratch project, for the block.
def with_active_slot(slot : Gori::SessionSlot, &)
  with_store_env do |store|
    slots = Gori::SessionSlots.new(store, [slot])
    Gori::Env.layer = Gori::Bindings.load(store, slots)
    slots.activate(slot.name).should be_true
    yield store, slots
  end
end
