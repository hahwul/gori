module Gori
  module Probe
    module Active
      # Which parameters share the next request, for a rule that has several payloads for each of them and
      # sends as many at once as the server takes.
      #
      # A parameter that takes only what it knows (a sort order) has the server refuse the whole request and
      # hides the others. So a set that was refused is asked again in halves, down to the one it was refused
      # for. That one goes by itself from there on, behind the others, which share a request again. Numbers,
      # dates and ids are refused most often and start in a set of their own.
      #
      # A last payload may be one for every parameter: it waits until the others are through with theirs.
      class PayloadRounds
        record Entry, payloads : Int32, typed : Bool

        def initialize(@entries : Array(Entry))
          @asked = Array(Int32).new(@entries.size, 0)
          @taken = Set(Int32).new # by the server, with a payload
          @alone = Set(Int32).new # refused by themselves
          # The halves left to ask of what was refused, the next one last, and whether it is a first half.
          @halves = [] of {Array(Int32), Bool}
        end

        # {entry, payload} of what goes into the next request, none when nothing is left to ask.
        def next : Array({Int32, Int32})
          set.map { |i| {i, @asked[i]} }
        end

        # What became of that request.
        def answered(refused : Bool) : Nil
          sent = set
          first = @halves.pop?.try(&.[1])
          return split(sent) if refused
          settle(sent, refused: false)
          # Then it was the other half that had them refused.
          split(@halves.pop[0]) if first
        end

        private def settle(sent : Array(Int32), refused : Bool) : Nil
          # One that has to be a number takes none of the other payloads either.
          sent.each { |i| @asked[i] = refused && @entries[i].typed ? @entries[i].payloads : @asked[i] + 1 }
          (refused ? @alone : @taken).concat(sent)
        end

        private def split(sent : Array(Int32)) : Nil
          if sent.size == 1
            # What is left of the halves was hidden by this one.
            @halves.clear
            return settle(sent, refused: true)
          end
          half = sent.size // 2
          @halves << {sent[half..], false} << {sent.first(half), true}
        end

        private def set : Array(Int32)
          @halves.last?.try { |half, _| return half }
          left = @entries.each_index.select { |i| @asked[i] < @entries[i].payloads }.to_a
          alone, together = left.partition { |i| @alone.includes?(i) }
          typed, known = together.partition { |i| @entries[i].typed && !@taken.includes?(i) }
          sets = {known, typed}
          sets.map(&.select { |i| more?(i) }).each { |telling| return telling unless telling.empty? }
          sets.each { |rest| return rest unless rest.empty? }
          alone.first(1)
        end

        private def more?(i : Int32) : Bool
          @asked[i] < @entries[i].payloads - 1
        end
      end
    end
  end
end
