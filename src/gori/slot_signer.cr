require "json"
require "./aws_sigv4"

module Gori
  # The request signer a session slot owns (#2298): which scheme signs a send going out as that
  # slot, and with whose key. AWS SigV4 is the only scheme there is.
  #
  # It stores the NAMES of env vars and never a credential, so nothing here is a secret: the slot
  # travels through the project database, an export and every listing. The values are read at the
  # moment of the send (`Env.effective_vars`), and a name with no usable value REFUSES the send.
  # An unsigned request would draw a 403 that reads as the target denying access.
  #
  # One line of text is the whole configuration, on every surface and in the stored row:
  #
  #   aws-sigv4 access=AWS_KEY secret=AWS_SECRET token=AWS_TOKEN region=us-east-1 service=s3
  #
  # `token`, `region` and `service` are optional. Region and service default to the credential
  # scope of the `Authorization` the request already carries.
  class SlotSigner
    SCHEME  = "aws-sigv4"
    EXAMPLE = "aws-sigv4 access=AWS_KEY secret=AWS_SECRET"
    KEYS    = {"access", "secret", "token", "region", "service"}

    # How every refusal below starts; `Outbound.unsigned?` recognises it.
    REFUSAL_PREFIX = "not signed, nothing sent: "

    def_equals @unreadable, @access, @secret, @token, @region, @service

    # Set when the stored row holds a signer this build cannot read (a newer gori's, a hand
    # edit). It is written back as it was found, and refuses every send until it is replaced:
    # reading it as "no signer" would send unsigned with no word.
    getter unreadable : JSON::Any?

    protected def initialize(@access : String, @secret : String, @token : String? = nil,
                             @region : String? = nil, @service : String? = nil, @unreadable : JSON::Any? = nil)
    end

    # The signer `raw` describes, nil for none (`off` or blank), or why it is not one. The
    # refusal never repeats the input: a pasted credential is what a wrong value usually is.
    def self.parse(raw : String) : (SlotSigner | String)?
      words = raw.scrub.split
      return nil if words.empty? || (words.size == 1 && words[0].downcase == "off")
      return "a signer starts with #{SCHEME}, e.g. #{EXAMPLE}" unless words.shift.downcase == SCHEME
      given = {} of String => String
      words.each do |word|
        key, eq, value = word.partition('=')
        return "#{SCHEME} takes #{KEYS.join("=, ")}=, each once" if eq.empty? || !KEYS.includes?(key) || given.has_key?(key)
        given[key] = value
      end
      missing = {"access", "secret"}.find { |key| !given.has_key?(key) }
      return "#{SCHEME} needs #{missing}=, the name of an env var" if missing
      {"access", "secret", "token"}.each do |key|
        next unless value = given[key]?
        given[key] = var_name(value) || return "#{key}= must be the NAME of an env var, never its value"
      end
      odd = {"region", "service"}.find { |key| given[key]?.try { |value| !AwsSigv4::SCOPE_TOKEN.matches?(value) } }
      return "#{odd}= takes letters, digits, `.`, `_` and `-`" if odd
      new(given["access"], given["secret"], given["token"]?, given["region"]?, given["service"]?)
    end

    # The bare name `value` spells (`AWS_KEY`, `$ENV.AWS_KEY`). An AWS secret with no `+` or `/`
    # in it is also a well-formed name, so 40 characters without a `_` is taken for the secret.
    private def self.var_name(value : String) : String?
      ref = Env.parse_ref?(value)
      return nil unless ref && ref.ns.env?
      ref.name.size == 40 && !ref.name.includes?('_') ? nil : ref.name
    end

    # The stored form of a slot's signer. Tolerant like `SessionSlot.parse_json`, in the one
    # direction that is safe here: see `unreadable`.
    def self.from_json(node : JSON::Any?) : SlotSigner?
      return nil if node.nil? || node.raw.nil?
      parsed = (raw = node.as_s?) ? parse(raw) : ""
      parsed.is_a?(String) ? new("", "", unreadable: node) : parsed
    end

    def to_json(json : JSON::Builder) : Nil
      (node = @unreadable) ? node.to_json(json) : json.string(to_s)
    end

    # The line `parse` reads back.
    def to_s(io : IO) : Nil
      return io << "unreadable" if @unreadable
      io << SCHEME << " access=" << @access << " secret=" << @secret
      {"token" => @token, "region" => @region, "service" => @service}.each { |key, v| io << ' ' << key << '=' << v if v }
    end

    # The env vars this signer reads that hold no value now, for a writing surface to mention.
    # Not a refusal there: the variable may be set next.
    def unset_vars : Array(String)
      return [] of String if @unreadable
      vars = Env.effective_vars
      [@access, @secret, @token].compact.reject { |name| vars[name]?.presence }
    end

    # `wire` signed, or the refusal (`Outbound.unsigned?`). The LAST pass over a request: nothing
    # may change a signed byte after it.
    #
    # `binary` is a send over HTTP/2 or HTTP/3. What is signed there is what the encoder will
    # carry, so its own projection is read back (`:authority`, the reframed gRPC body), and the
    # headers written are lower-case, which those protocols require and which a send that
    # preserves field case does not fix up.
    #
    # Only the four headers in `AwsSigv4::OWNED` change. A captured security token goes when this
    # signer names none: it belongs to the credential being replaced.
    def sign(wire : Bytes, scheme : String, host : String, port : Int32, *, binary : Bool = false,
             reframe_grpc : Bool = false, at : Time = Time.utc) : Bytes | String
      return refuse("the slot's signer cannot be read by this version of gori; set it again") if @unreadable
      credentials = read_credentials
      return credentials if credentials.is_a?(String)
      method, target, fields, body = binary ? binary_message(wire, scheme, host, port, reframe_grpc) : h1_message(wire)
      before = fields.select(&.[0].==("authorization")).each.compact_map { |(_, value)| AwsSigv4::Signed.parse?(value) }.first?
      region = @region || before.try(&.region) || return refuse(no_scope("region"))
      service = @service || before.try(&.service) || return refuse(no_scope("service"))
      added = AwsSigv4.sign(method, target, fields, body, credentials, region, service, at,
        before.try(&.headers) || [] of String)
      return refuse(added) if added.is_a?(String)
      write(wire, added, binary)
    rescue ex : Gori::Error # a request HTTP/2 cannot carry, which the send would raise as well
      refuse(ex.message || "the request cannot be encoded")
    end

    private def refuse(why : String) : String
      "#{REFUSAL_PREFIX}#{why}"
    end

    private def no_scope(what : String) : String
      "the request has no #{AwsSigv4::ALGORITHM} Authorization to read the #{what} from; add #{what}= to the slot's signer"
    end

    private def read_credentials : AwsSigv4::Credentials | String
      vars = Env.effective_vars
      access, secret, token = {@access, @secret, @token}.map do |name|
        next unless name
        value = vars[name]?
        spelled = Env.spell(name, Env::Namespace::Env)
        return refuse("env var #{spelled} is not set") if value.nil? || value.empty?
        # A line break would write a header of its own, and a stray space signs with another key.
        return refuse("env var #{spelled} holds a space, control or non-ASCII character") if value.each_byte.any? { |b| b <= 0x20 || b >= 0x7f }
        return refuse("env var #{spelled} is not an access key ID") if name == @access && value.each_char.any?(&.in?('/', ','))
        value
      end
      AwsSigv4::Credentials.new(access || "", secret || "", token)
    end

    # {method, target, header fields, payload} of an HTTP/1.1 request, read with the line rules
    # the overlay writes by. Malformed lines are the operator's payload: nothing is refused here.
    private def h1_message(wire : Bytes) : {String, String, Array({String, String}), Bytes}
      boundary = SessionSlot.head_length(wire)
      lines = SessionSlot.split_head_lines(String.new(wire[0, boundary])).map(&.[0]).skip_while(&.empty?)
      fields = [] of {String, String}
      lines.each_with_index do |line, i|
        next if i == 0
        break if line.empty?
        if line.byte_at(0).in?(0x20_u8, 0x09_u8) # a continuation of the field above
          fields[-1] = {fields[-1][0], "#{fields[-1][1]} #{line}"} unless fields.empty?
        elsif colon = line.byte_index(':'.ord)
          fields << {line.byte_slice(0, colon).strip.downcase, line.byte_slice(colon + 1)}
        end
      end
      body = wire[boundary..]
      chunked = fields.any? { |(name, value)| name == "transfer-encoding" && value.downcase.includes?("chunked") }
      body = Proxy::Codec::ContentDecode.dechunk(body) if chunked
      method, _, rest = (lines[0]? || "").partition(' ')
      target, sp, version = rest.rpartition(' ')
      {method, sp.empty? || !version.starts_with?("HTTP/") ? rest : target, fields, body}
    end

    private def binary_message(wire : Bytes, scheme : String, host : String, port : Int32,
                               reframe_grpc : Bool) : {String, String, Array({String, String}), Bytes}
      fields, body = Repeater::H2Engine.parse_request(wire, scheme, host, port, reframe_grpc: reframe_grpc)
      method = target = ""
      named = [] of {String, String}
      fields.each do |(name, value)|
        case name
        when ":method"          then method = value
        when ":path"            then target = value
        when ":authority"       then named << {"host", value}
        when .starts_with?(':') then next
        else                         named << {name, value}
        end
      end
      {method, target, named, body || Bytes.empty}
    end

    # `added` upserted in place, through the slot overlay's own header rules. A name that is
    # there twice, or in a case HTTP/2 forbids, is removed first and appended once.
    private def write(wire : Bytes, added : Array({String, String}), binary : Bool) : Bytes
      set = added.map { |(name, value)| {binary ? name.downcase : name, value} }
      present = SessionSlot.split_head_lines(String.new(wire[0, SessionSlot.head_length(wire)])).map(&.[0].partition(':')[0].strip)
      drop = set.compact_map do |(name, _)|
        same = present.select { |p| p.compare(name, case_insensitive: true) == 0 }
        name if same.size > 1 || (binary && same.any?(&.!=(name)))
      end
      drop << AwsSigv4::SECURITY_TOKEN unless @token
      SessionSlot.overlay_wire(wire, SessionSlot.new(SCHEME, set_headers: set, remove_headers: drop))
    end
  end
end
