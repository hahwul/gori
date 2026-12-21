require "../store"
require "../miner/types"
require "./active/types"

module Gori
  module Probe
    # The ledger of markers gori planted in a target (#2273), and the one grammar that finds
    # them again. An active check reads its marker in the response to the request that carried
    # it; a value the target STORED comes back later, on a request that never held it. So the
    # send records each marker here (`record`), and the passive `second_order_reflection` rule
    # looks up whatever `each_token` finds in a captured response.
    #
    # A response is scanned once for the token SHAPE and each match is one keyed read, so the
    # cost does not grow with the ledger. Two shapes, because both were on the wire before the
    # ledger existed and each is pinned where it is minted: `Miner::Canary` (`gq` + 8 hex, the
    # active rules' per-parameter canary) and the wide marker below (`CachePoisoning`).
    #
    # Named Planted for the reason `OutOfBand` is not `Oast`: it is the in-band twin of that
    # module, and the split is the same. Nothing is emitted on the plant alone.
    module Planted
      # The ledger read a passive scan is handed. A Proc so `Passive` stays Store-free.
      alias Lookup = Proc(String, Store::PlantedToken?)

      WIDE_LEN = 20 # "gori" + 16 hex

      # A wide marker: 64 random bits, for a check that plants one value per run.
      def self.fresh : String
        "gori#{Random::Secure.hex(8)}"
      end

      # Yield {offset, length} of every ledger-shaped token in `bytes`, in one pass. `Slice#index`
      # is memchr, so the walk between candidate `g`s is libc's (see `Miner::Canary.each_token`).
      def self.each_token(bytes : Bytes, & : Int32, Int32 ->) : Nil
        i = 0
        while i < bytes.size && (at = bytes.index(0x67_u8, i))
          len = token_len(bytes, at)
          yield at, len if len > 0
          i = at + {len, 1}.max
        end
      end

      # Is `s` exactly one ledger token?
      def self.shaped?(s : String) : Bool
        bytes = s.to_slice
        !bytes.empty? && token_len(bytes, 0) == bytes.size
      end

      private def self.token_len(bytes : Bytes, at : Int32) : Int32
        left = bytes.size - at
        if left >= Miner::Canary::LEN && Miner::Canary.at?(bytes, at)
          Miner::Canary::LEN
        elsif left >= WIDE_LEN && bytes.unsafe_fetch(at + 1) == 0x6f_u8 &&
              bytes.unsafe_fetch(at + 2) == 0x72_u8 && bytes.unsafe_fetch(at + 3) == 0x69_u8 &&
              Miner::Canary.hex_tail?(bytes, at + 4) && Miner::Canary.hex_tail?(bytes, at + 12)
          WIDE_LEN
        else
          0
        end
      end

      NAME_MAX = 128

      # Persist the markers one sent request carried. THE writer: the TUI analyzer, the headless
      # scan and the cache poisoning check all come through here. A `Param#canary` that is not a
      # ledger token (a captured value, a path) is not a marker and is skipped. Store failures
      # are swallowed, as in `OutOfBand.record`: an unrecorded plant costs one missed finding.
      def self.record(store : Store, rule_id : String, params : Array(Active::Param),
                      host : String, flow_id : Int64?) : Nil
        marks = params.compact_map do |p|
          {p.canary, p.location, p.name.scrub[0, NAME_MAX]} if shaped?(p.canary)
        end
        store.insert_probe_planted(marks, rule_id, host, (flow_id && flow_id > 0) ? flow_id : nil)
      rescue DB::Error | SQLite3::Exception
      end

      def self.lookup(store : Store) : Lookup
        ->(token : String) { store.probe_planted(token) }
      end
    end
  end
end
