require "json"

module Gori::Steps
  # One thing a variant does differently from the normal run. `step` is the scenario step's row
  # id, not its position, so reordering the scenario does not point it at another request.
  struct Edit
    enum Kind
      Skip   # do not send it
      Repeat # send it `count` times in a row
      Move   # send it at position `to` (1-based, among the scenario's steps)
      Slot   # send it as the session slot `slot`

      def token : String
        to_s.downcase
      end
    end

    # Repeats of one step. A flow is sent to see what changes, not to flood: past this it is a
    # Fuzzer run.
    MAX_REPEAT = 20

    getter kind : Kind
    getter step : Int64
    getter count : Int32
    getter to : Int32
    getter slot : String

    def initialize(@kind : Kind, @step : Int64, @count : Int32 = 0, @to : Int32 = 0, @slot : String = "")
    end

    def self.skip(step : Int64) : Edit
      new(Kind::Skip, step)
    end

    def self.repeat(step : Int64, count : Int32) : Edit
      new(Kind::Repeat, step, count: count)
    end

    def self.move(step : Int64, to : Int32) : Edit
      new(Kind::Move, step, to: to)
    end

    def self.send_as(step : Int64, slot : String) : Edit
      new(Kind::Slot, step, slot: slot)
    end

    # What the edit does to the step labelled `label`: the variant's name when it was given none.
    def describe(label : String) : String
      case kind
      in .skip?   then "no #{label}"
      in .repeat? then "#{label} ×#{count}"
      in .move?   then "#{label} at #{to}"
      in .slot?   then "#{label} as #{slot}"
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "kind", kind.token
        json.field "step", step
        json.field "count", count if kind.repeat?
        json.field "to", to if kind.move?
        json.field "slot", slot if kind.slot?
      end
    end

    # The stored list, or nil when this build cannot read all of it: a variant missing one of
    # its edits is another variant, so it must be refused rather than run.
    def self.parse_list(raw : String) : Array(Edit)?
      JSON.parse(raw).as_a.map { |node| parse(node) || return nil }
    rescue JSON::ParseException | TypeCastError
      nil
    end

    private def self.parse(node : JSON::Any) : Edit?
      h = node.as_h? || return nil
      step = int(h, "step")
      case Kind.parse?(h["kind"]?.try(&.as_s?) || "")
      in Nil    then nil
      in .skip? then skip(step)
      in .repeat?
        count = int(h, "count")
        repeat(step, count.to_i) if 2 <= count <= MAX_REPEAT
      in .move?
        to = int(h, "to")
        move(step, to.to_i) if 1 <= to <= Int32::MAX
      in .slot?
        h["slot"]?.try(&.as_s?).presence.try { |slot| send_as(step, slot) }
      end
    end

    private def self.int(h : Hash(String, JSON::Any), key : String) : Int64
      h[key]?.try(&.as_i64?) || 0_i64
    end
  end
end
