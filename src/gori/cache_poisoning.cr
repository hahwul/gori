require "./ascii_bytes"
require "./authorize/engine"
require "./authorize/identity"
require "./authorize/passive"
require "./cache_deception"
require "./cache_status"
require "./discover/headers"
require "./proxy/codec/content_decode"
require "./proxy/codec/http1"
require "./probe/planted"
require "./repeater/flow_request"
require "./store/models"

module Gori
  # Web cache POISONING check (#2272): does an input the cache leaves out of its key change a
  # response the cache then serves to a request that never sent it? Borrows `Authorize::Engine`
  # the way `CacheDeception` does, so every send goes through the same sender and `Outbound`.
  #
  # Every send carries a fresh cache buster, so a poisoned entry is one only this check can
  # reach. Two preflights refuse the flow when a fresh buster draws a cache hit: the
  # buster is not in the key, and an injection would land in the entry real users get.
  module CachePoisoning
    CANARY = "{canary}"

    PREFLIGHT_NAME = "cache-poisoning-preflight"
    POISON_NAME    = "cache-poisoning-poison"
    PROBE_NAME     = "cache-poisoning-probe"
    CONTROL_NAME   = "cache-poisoning-control"
    ANONYMOUS_NAME = "cache-poisoning-anonymous"

    # Two, because the first fresh buster misses on a cold entry even when the buster is not
    # keyed; it stores that entry, and the second one then hits. Two also cover a cache that
    # stores on the second request.
    PREFLIGHTS = 2

    enum Verdict
      # The canary came back on a request that did not send it, under the poisoned buster
      # only. The cache stored a response the input changed.
      Poisoned
      # The response reflected the input, but a request without it did not get the canary:
      # the input is keyed, or the response was not cached.
      Reflected
      # The response did not carry the canary.
      Clean
      # Inconclusive: the control under a new buster carried the canary too (state that is not
      # tied to the buster), a fresh buster drew a cache hit, so the buster is not keyed, or
      # only the captured session was served the poisoned entry.
      Review
      Blocked
      Errored

      def label : String
        case self
        in Poisoned  then "poisoned"
        in Reflected then "reflected"
        in Clean     then "clean"
        in Review    then "review"
        in Blocked   then "blocked"
        in Errored   then "errored"
        end
      end

      def poisoned? : Bool
        self == Poisoned
      end
    end

    # An unkeyed-input candidate the operator names, usually a Miner finding.
    struct Input
      enum Kind
        Header
        Param
      end

      getter kind : Kind
      getter name : String
      # The value with `{canary}` where the unique marker goes.
      getter template : String

      def initialize(@kind : Kind, @name : String, @template : String = CANARY)
      end

      # `NAME` or `NAME: VALUE`, or why it is refused.
      def self.header(spec : String) : Input | String
        name, sep, value = spec.partition(':')
        value = sep.empty? ? CANARY : value.lstrip(" \t")
        unless Proxy::Codec::Http1.header_name_safe?(name)
          return "header #{name.inspect} is not a header name (an RFC 7230 token)"
        end
        return "header #{name} value may not contain CR or LF" unless Discover::Headers.safe_value?(value)
        canary_error("header #{name}", value) || new(Kind::Header, name, value)
      end

      # `NAME` or `NAME=VALUE`, or why it is refused.
      def self.param(spec : String) : Input | String
        name, sep, value = spec.partition('=')
        value = CANARY if sep.empty?
        if name.empty? || !Proxy::Codec::Http1.request_token_safe?(name) || !Proxy::Codec::Http1.request_token_safe?(value)
          return "param #{spec.inspect} must be NAME or NAME=VALUE without whitespace or control bytes"
        end
        canary_error("param #{name}", value) || new(Kind::Param, name, value)
      end

      private def self.canary_error(what : String, value : String) : String?
        return nil if value.includes?(CANARY)
        "#{what} value must contain #{CANARY}, the placeholder for the marker gori looks for in the response"
      end

      def value(canary : String) : String
        @template.gsub(CANARY, canary)
      end

      def label : String
        @kind.header? ? "header #{@name}" : "param #{@name}"
      end
    end

    struct InputResult
      getter input : Input
      # nil when the input was never sent (the preflight decided the flow).
      getter canary : String?
      getter verdict : Verdict
      # In send order: poison, probe, control. Each is sent only when the previous one carried
      # the canary.
      getter trials : Array(Authorize::Trial)
      # The probe again without Cookie/Authorization, sent when the capture carries them and
      # the rest read `poisoned`: an entry only the captured session reaches is not shared.
      getter anonymous : Authorize::Trial?

      def initialize(@input, @canary, @verdict, @trials = [] of Authorize::Trial, @anonymous = nil)
      end

      def poison : Authorize::Trial?
        @trials[0]?
      end

      def probe : Authorize::Trial?
        @trials[1]?
      end

      def control : Authorize::Trial?
        @trials[2]?
      end

      # The poison and the control are each the first request for a fresh buster, so a cache
      # hit on either means the buster is not part of the cache key.
      def fresh_buster_hit? : Bool
        {poison, control}.any? { |t| !t.nil? && CachePoisoning.cache_hit?(t) }
      end

      # Corroboration only: many caches send no hit header, and the canary is the evidence.
      def probe_cache : CacheStatus::Signal
        probe.try { |t| CacheStatus.classify(t.response_head) } || CacheStatus::Signal::None
      end
    end

    struct Report
      getter flow_id : Int64?
      getter method : String
      getter url : String
      getter preflight : Authorize::Trial?
      # true: the preflights were announced cache misses. false: a fresh buster drew a cache
      # hit, and no input was sent after it. nil: unknown, because the preflight got no answer
      # or the responses carry no cache signal (an ignored buster cannot be ruled out).
      getter buster_keyed : Bool?
      getter results : Array(InputResult)
      getter blocked_reason : String?
      getter sent_count : Int32
      # `stop` ended the run before every input was checked; `results` holds the finished ones.
      getter? partial : Bool

      def initialize(@flow_id, @method, @url, @preflight, @buster_keyed, @results,
                     @blocked_reason, @sent_count, @partial = false)
      end

      def poisoned? : Bool
        @results.any?(&.verdict.poisoned?)
      end
    end

    # `CacheDeception.skip_reason` without its `:nothing_to_strip` rung: this check strips
    # nothing. An unsafe method's side effect runs once per preflight and up to three
    # times per input.
    def self.skip_reason(detail : Store::FlowDetail, unsafe : Bool) : Symbol?
      row = detail.row
      return :incomplete unless row.state.complete?
      return :short_circuited if row.short_circuited?
      return :pseudo_header_head if Repeater::FlowRequest.pseudo_header_head?(detail.request_head)
      return :unsafe_method unless unsafe || Authorize::Passive::SAFE_METHODS.includes?(row.method.upcase)
      nil
    end

    # Sends the preflights, then per input a poison, a probe when the poison reflected the canary,
    # and a control when the probe carried it. nil when `stop` ended the run before any input
    # was judged; a later stop returns the finished inputs as a partial report.
    def self.check(engine : Authorize::Engine, detail : Store::FlowDetail, inputs : Array(Input),
                   stop : Proc(Bool)? = nil) : Report?
      sent = 0
      blocked_reason = nil.as(String?)
      send = ->(identity : Authorize::Identity, pairs : Array(String), drop : String?) do
        target = Repeater::FlowRequest.target_with_query(detail, pairs, drop: drop) ||
                 raise Gori::Error.new("the captured request has no replaceable request-target")
        result = engine.run(detail, [identity], stop, request_target: target)
        if result
          sent += result.sent_count
          blocked_reason ||= result.blocked_reason
        end
        result
      end

      preflight = nil.as(Authorize::Trial?)
      decided = nil.as(Verdict?)
      PREFLIGHTS.times do
        pre = send.call(identity(PREFLIGHT_NAME), [Repeater::FlowRequest.cache_buster], nil) || return nil
        preflight = pre.trials.first
        decided = preflight_verdict(pre)
        break if decided
      end
      credentialed = CacheDeception.credentialed?(detail)
      results, keyed = check_inputs(inputs, decided, preflight, credentialed, send)
      return nil if results.empty?
      row = detail.row
      Report.new(row.id > 0 ? row.id : nil, row.method, row.url, preflight, keyed, results,
        blocked_reason, sent, results.size < inputs.size)
    end

    # Record every canary this report sent in the planted-token ledger (#2273), so a response
    # that renders one later, outside the cache this check tests, is reported as second-order
    # reflection. One call for both surfaces.
    def self.record_planted(store : Store, report : Report, host : String) : Nil
      params = report.results.compact_map do |r|
        r.canary.try { |c| Probe::Active::Param.new(r.input.kind.header? ? "header" : "query", r.input.name, c) }
      end
      Probe::Planted.record(store, "cache_poisoning", params, host, report.flow_id)
    end

    # Each input's result, and whether the buster is keyed. A cache hit under a fresh buster
    # settles the inputs after it without sending them; a stop ends the list early.
    private def self.check_inputs(inputs : Array(Input), decided : Verdict?, preflight : Authorize::Trial?,
                                  credentialed : Bool,
                                  send : Proc(Authorize::Identity, Array(String), String?, Authorize::Target?)) : {Array(InputResult), Bool?}
      keyed = if decided
                decided.review? ? false : nil
              elsif preflight.try { |t| CacheStatus.classify(t.response_head).miss? }
                true
              end
      results = [] of InputResult
      inputs.each do |input|
        if verdict = decided
          results << InputResult.new(input, nil, verdict)
          next
        end
        result = check_input(input, credentialed, send) || break
        results << result
        if result.fresh_buster_hit?
          keyed = false
          decided = Verdict::Review
        end
      end
      {results, keyed}
    end

    # Every send drops the request's no-cache headers: a cache that honours them neither stores
    # nor serves the entry, so an unkeyed input would read `reflected`.
    private def self.identity(name : String, set : Array({String, String}) = [] of {String, String},
                              literal : Array(String) = [] of String,
                              remove : Array(String) = [] of String) : Authorize::Identity
      Authorize::Identity.new(name, set_headers: set,
        remove_headers: CacheStatus::REQUEST_NO_CACHE_HEADERS + remove, literal_headers: literal)
    end

    def self.cache_hit?(trial : Authorize::Trial) : Bool
      CacheStatus.classify(trial.response_head).hit?
    end

    # The verdict a preflight settles for every input, or nil when the inputs may be sent.
    private def self.preflight_verdict(pre : Authorize::Target) : Verdict?
      trial = pre.trials.first
      if pre.fully_blocked?
        Verdict::Blocked
      elsif trial.summary.error
        Verdict::Errored
      elsif cache_hit?(trial)
        Verdict::Review
      end
    end

    private def self.check_input(input : Input, credentialed : Bool,
                                 send : Proc(Authorize::Identity, Array(String), String?, Authorize::Target?)) : InputResult?
      canary = Probe::Planted.fresh
      buster = Repeater::FlowRequest.cache_buster
      # A param the capture already carries leaves the poison and the probe, so the canary is
      # the only value an origin reads and the probe is the poison minus the param.
      drop = input.kind.param? ? input.name : nil
      trials = [] of Authorize::Trial
      loop do
        if verdict = judge(canary, trials)
          return InputResult.new(input, canary, verdict, trials) unless verdict.poisoned? && credentialed
          return confirm_anonymous(input, canary, trials, buster, drop, send)
        end
        id, pairs, dropped = case trials.size
                             when 0 then {*poison_send(input, canary, buster), drop}
                             when 1 then {identity(PROBE_NAME), [buster], drop}
                             else        {identity(CONTROL_NAME), [Repeater::FlowRequest.cache_buster], nil}
                             end
        target = send.call(id, pairs, dropped) || return nil
        trials.concat(target.trials)
        return InputResult.new(input, canary, Verdict::Blocked, trials) if target.fully_blocked?
      end
    end

    # The probe once more without the captured credentials. nil when stopped.
    private def self.confirm_anonymous(input : Input, canary : String, trials : Array(Authorize::Trial),
                                       buster : String, drop : String?,
                                       send : Proc(Authorize::Identity, Array(String), String?, Authorize::Target?)) : InputResult?
      anon = send.call(identity(ANONYMOUS_NAME, remove: CacheDeception::ANONYMOUS_STRIP), [buster], drop) || return nil
      trial = anon.trials.first
      verdict = if anon.fully_blocked?
                  Verdict::Blocked
                elsif trial.summary.error
                  Verdict::Errored
                else
                  carries?(trial, canary) ? Verdict::Poisoned : Verdict::Review
                end
      InputResult.new(input, canary, verdict, trials, trial)
    end

    # The probe repeats this send minus the input, so a param goes after the buster.
    private def self.poison_send(input : Input, canary : String,
                                 buster : String) : {Authorize::Identity, Array(String)}
      value = input.value(canary)
      if input.kind.header?
        # Literal, so a `$NAME` in the operator's value goes out as typed (P7).
        {identity(POISON_NAME, [{input.name, value}], [input.name]), [buster]}
      else
        {identity(POISON_NAME), [buster, "#{input.name}=#{value}"]}
      end
    end

    # The verdict for the trials sent so far (poison, probe, control), or nil when the next
    # one is needed. Pure, so it is spec'd without a socket.
    def self.judge(canary : String, trials : Array(Authorize::Trial)) : Verdict?
      trials.each_with_index do |trial, i|
        return Verdict::Errored if trial.summary.error
        return Verdict::Review if i != 1 && cache_hit?(trial)
        carried = carries?(trial, canary)
        case i
        when 0 then return Verdict::Clean unless carried
        when 1 then return Verdict::Reflected unless carried
        else        return carried ? Verdict::Review : Verdict::Poisoned
        end
      end
      nil
    end

    # The canary anywhere in the response head or the content-decoded body.
    def self.carries?(trial : Authorize::Trial, canary : String) : Bool
      needle = canary.to_slice
      head = trial.response_head
      return true if head && AsciiBytes.index(head, needle)
      body = trial.response_body || return false
      decoded, _ = Proxy::Codec::ContentDecode.decode(head, body)
      !AsciiBytes.index(decoded || body, needle).nil?
    end
  end
end
