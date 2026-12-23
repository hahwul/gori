require "../entity"
require "./reference"

module Gori::Steps
  # One step's answer, reduced to what two runs of it are compared by. `body` is the DECODED
  # entity (`Entity.bytes`): a gzip'd body compressed twice need not give the same bytes.
  record Reply, status : Int32?, head : Bytes? = nil, body : Bytes? = nil do
    def self.wire(status : Int32?, head : Bytes?, body : Bytes?) : Reply
      new(status, head, Entity.bytes(head, body))
    end
  end

  # One thing that differs from the normal run. `key` names it (`HTTP status`, `Location`, a JSON
  # path), or is empty for a line of a text body. nil on one side means that side has none.
  record Change, key : String, was : String?, now : String? do
    def rows : Array({Char, String})
      rows = [] of {Char, String}
      was.try { |v| rows << {'-', labelled(v)} }
      now.try { |v| rows << {'+', labelled(v)} }
      rows
    end

    # `paid: true → false`, for a table cell or one line of output.
    def summary : String
      if (a = was) && (b = now)
        return "#{key}: #{a} → #{b}" unless key.empty?
        return "- #{a} + #{b}"
      end
      rows.map { |(sign, text)| "#{sign} #{text}" }.first? || ""
    end

    private def labelled(v : String) : String
      key.empty? ? v : "#{key}: #{v}"
    end
  end

  # What one answer changed against the normal run's. `unsteady` names what differed between the
  # two normal runs and was left out for it.
  record Comparison, changes : Array(Change), unsteady : Array(String) = [] of String, note : String? = nil do
    def same? : Bool
      changes.empty?
    end

    def summary : String
      return "" unless first = changes.first?
      more = changes.size - 1
      more > 0 ? "#{first.summary} (+#{more} more)" : first.summary
    end
  end
end
