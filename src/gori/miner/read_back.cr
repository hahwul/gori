require "../env"
require "../repeater/flow_request"
require "./inject"
require "./types"

module Gori::Miner
  # Methods whose replay changes nothing on the target. Same set as `Probe::Active::SAFE_METHODS`
  # and `Authorize::Passive::SAFE_METHODS`.
  SAFE_METHODS = {"GET", "HEAD", "OPTIONS"}

  # The request's method when every probe built from it may WRITE to the target, else nil.
  def self.write_method(request : Bytes) : String?
    method = Repeater::FlowRequest.method_and_target(request).try(&.first)
    method && !SAFE_METHODS.includes?(method.upcase) ? method : nil
  end

  # What a mine of a state-changing request does to the target, said before it starts. A note
  # and not a gate: the operator picked this request, and mass assignment can only be mined by
  # writing.
  def self.write_note(request : Bytes, values : Array(String) = [] of String) : String?
    return nil unless method = write_method(request)
    kept = values.empty? ? "a random gori value" : "a random gori value, or #{spell_values(values, "or")}"
    "every probe is a #{method}, so a field the target accepts keeps #{kept}"
  end

  # What a mine of a state-changing request left in the target.
  #
  # A probe is judged on its OWN answer, so a field the target stores without echoing it (mass
  # assignment on a `PUT /me` that answers `{"ok":true}`) read as absent while gori's value sat
  # in the account. One GET of the same URL after the run shows it: every value sent is a unique
  # canary, so one found there names the parameter it was sent under. Before that is believed, one
  # more write carries only a made-up name: an endpoint that keeps that too keeps anything.
  #
  # Known miss: an endpoint that REPLACES the whole object on each write keeps only the last
  # probe's names. Reading back after every bucket would cost a request per bucket and race the
  # other workers' writes.
  class ReadBack
    # `depth` is the pass it was sent in (`Engine#go_to`).
    record Hit, name : String, location : Location, canary : String, depth : Int32

    # canary => where it was sent; nil for a made-up control or padding name.
    @sent = Hash(String, {Location, String, Int32}?).new

    # The outcome, once the read went out, in the words every surface prints. nil until then.
    property note : String?

    def record(location : Location, pairs : Array({String, String}), depth : Int32 = 0) : Nil
      pairs.each { |(name, canary)| @sent[canary] = {location, name, depth} }
    end

    def record_control(pairs : Array({String, String})) : Nil
      pairs.each { |(_, canary)| @sent[canary] = nil }
    end

    # Did the target keep a value sent under a name that means nothing? Then it keeps every
    # field it is given, and a stored candidate says nothing about that candidate.
    def stores_anything?(seen : Set(String)) : Bool
      seen.any? { |canary| @sent.has_key?(canary) && @sent[canary].nil? }
    end

    # The candidates whose value is in the target now, one per name.
    def hits(seen : Set(String)) : Array(Hit)
      seen.compact_map do |canary|
        next unless found = @sent[canary]?
        Hit.new(found[1], found[0], canary, found[2])
      end.uniq! { |hit| {hit.location, hit.name} }
    end

    # The GET that reads the object back: the mined request's own target and headers (its
    # session among them) without the body and the headers that describe one.
    def self.request(base : Bytes) : Bytes?
      return nil unless get = Repeater::FlowRequest.replace_method(base, "GET")
      head, _, eol = Inject.split(get)
      kept = String.new(head).split(eol).reject do |line|
        BODY_HEADERS.includes?(line.partition(':').first.strip.downcase)
      end
      (kept.join(eol) + eol + eol).to_slice
    end

    BODY_HEADERS = Set{"content-length", "content-type", "content-encoding", "transfer-encoding",
                       "expect", "trailer"}
  end
end
