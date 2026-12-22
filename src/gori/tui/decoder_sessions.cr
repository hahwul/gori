require "json"

module Gori::Tui
  # The wire form of the Decoder tab's open sub-tabs, stored per project under
  # `Store::DECODER_SESSIONS_KEY`. Kept out of DecoderController so the codec is testable
  # without a live Host/Session, and tolerant on read for the same reason the settings.json
  # parser is: the value is a plain row in the project db that a person can hand-edit.
  #
  # Shape: `[{"input": "...", "chain": "...", "name": "..."}]`.
  module DecoderSessions
    alias Tuple3 = {String, String, String}

    # Malformed JSON, a non-array, or a non-object entry yields nothing rather than raising:
    # a corrupt row must cost the operator their restored sub-tabs, never the whole tab.
    # Missing fields default to "" (a blank session is valid — an empty sub-tab).
    def self.parse(raw : String) : Array(Tuple3)
      sessions = [] of Tuple3
      pull = JSON::PullParser.new(raw)
      pull.read_array do
        case pull.kind
        when .begin_object?
          sessions << read_session(pull)
        when .begin_array?
          pull.read_array { pull.skip }
        when .null?, .bool?, .int?, .float?, .string?
          # PullParser#skip suppresses the first key of a following
          # object when used directly on an array element (Crystal 1.22).
          pull.read_next
        else
          pull.raise("Expected a session value")
        end
      end
      pull.kind.eof? ? sessions : [] of Tuple3
    rescue JSON::ParseException
      [] of Tuple3
    end

    # Skip unknown subtrees without building a JSON::Any graph. As in
    # JSON.parse, the last value wins even when it has the wrong type.
    private def self.read_session(pull : JSON::PullParser) : Tuple3
      input = chain = name = ""
      pull.read_object do |key|
        case key
        when "input" then input = read_text(pull)
        when "chain" then chain = read_text(pull)
        when "name"  then name = read_text(pull)
        else              pull.skip
        end
      end
      {input, chain, name}
    end

    private def self.read_text(pull : JSON::PullParser) : String
      return pull.read_string if pull.kind.string?
      pull.skip
      ""
    end

    # The list to store: `ours` when the stored list `theirs` is still `base` (what this window
    # last read or wrote), else `theirs` with this window's own changes applied. A sub-tab both
    # windows edited is kept twice rather than losing either text.
    def self.merge(base : Array(Tuple3), ours : Array(Tuple3), theirs : Array(Tuple3)) : Array(Tuple3)
      return ours if theirs == base
      added = without(ours, base).reject(&.all?(&.empty?))
      without(theirs, without(base, ours)) + added
    end

    # `list` minus one occurrence per entry of `taken`: two equal sub-tabs are two sub-tabs.
    private def self.without(list : Array(Tuple3), taken : Array(Tuple3)) : Array(Tuple3)
      left = taken.tally
      list.reject { |s| (n = left[s]?) && n > 0 && (left[s] = n - 1) }
    end

    # `name` is omitted when unset, mirroring the legacy serializer.
    def self.to_json(sessions : Array(Tuple3)) : String
      JSON.build do |j|
        j.array do
          sessions.each do |(input, chain, name)|
            j.object do
              j.field "input", input
              j.field "chain", chain
              j.field "name", name unless name.empty?
            end
          end
        end
      end
    end
  end
end
