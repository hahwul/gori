# A scripted origin for driving active rules through `Active.analyze` with no socket. The
# handler maps one request's wire text to {status line, extra header lines, body}; every request
# the analyzer sent is kept in `wire`, in order.
class ProbeSimOrigin < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin
  getter wire = [] of String

  def initialize(@handler : String -> {String, String, String}, @origin = Gori::Fuzz::Origin.new("https", "acme.test", 443))
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    send(bytes, nil)
  end

  def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Gori::Repeater::Result
    req = String.new(bytes)
    @wire << req
    status, headers, body = @handler.call(req)
    head = "HTTP/1.1 #{status}\r\n#{headers}Content-Length: #{body.bytesize}\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, body.to_slice, nil, 1_000_i64)
  end
end

# Run exactly ONE active rule (by id) through `Active.analyze`, every other rule switched off.
# The stored set records deviation from default, so a default-OFF rule is switched ON by its
# presence and every default-ON rule other than `id` is switched OFF by its presence. Each `backend` is
# a new server under one name, so what rules remember of it is dropped unless `remember` is set.
def probe_run_only(id : String, detail : Gori::Store::FlowDetail, backend : Gori::Fuzz::Backend,
                   opts = Gori::Probe::Active::Options::DEFAULT, seen : Set(String)? = nil,
                   remember : Bool = false) : Array(Gori::Probe::Detection)
  unless remember
    Gori::Probe::Active::JwtKeyConfusion::KEYLESS.clear
    Gori::Probe::Active::NginxAliasTraversal::REFUSED.clear
  end
  ids = Gori::Probe::Active::RULES.map(&.info.id).to_set
  defaults_off = Gori::Probe::DEFAULT_DISABLED_RULES
  disabled = ids.reject { |i| i == id || defaults_off.includes?(i) }.to_set
  disabled << id if defaults_off.includes?(id)
  Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: backend,
    opts: opts, disabled: disabled, seen: seen)
end
