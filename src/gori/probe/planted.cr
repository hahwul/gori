require "../store"
require "../miner/types"
require "./active/types"

module Gori
  module Probe
    # The ledger of markers gori planted in a target (#2273). An active check reads its marker
    # in the response to the request that carried it; a value the target STORED comes back
    # later, on a request that never held it. So the send records each marker here (`record`),
    # and the passive `second_order_reflection` rule looks up the tokens it finds in a
    # captured response.
    #
    # A ledger token is a `Miner::Canary`, the per-parameter canary the active rules mint, and
    # that module is the one home of its shape: a response is scanned once with
    # `Canary.each_token` and its matches are one keyed batch read, so the cost does not grow
    # with the ledger.
    #
    # Named Planted for the reason `OutOfBand` is not `Oast`: it is the in-band twin of that
    # module, and the split is the same. Nothing is emitted on the plant alone.
    #
    # KNOWN LIMIT. A row is written after the probe's send returns, as `OutOfBand.record` is,
    # because a row for a request that never left would name a plant that did not happen. So a
    # response that renders the marker while its planting probe is still in flight is scanned
    # before the row exists, and a flow is scanned once: that one rendering is missed, the
    # next capture of the page is not. Writing first and deleting on a refused send would
    # close it at the price of two writer round trips per refused probe and a second callback
    # through `Active.analyze`.
    module Planted
      # The ledger read a passive scan is handed: the rows among these tokens, in one batch. A
      # Proc so `Passive` stays Store-free.
      alias Lookup = Proc(Array(String), Array(Store::PlantedToken))

      NAME_MAX = 128

      # Persist the markers one sent request carried. THE writer: the TUI analyzer and the
      # headless scan both come through here. Only a param its plan MINTED counts
      # (`Active::Param#minted`): about eight rules carry a captured `raw_value` in the same
      # field, and a Miner flow's own canary there has the shape without ever being planted.
      # The shape is still checked, so nothing the scan cannot find enters the ledger. Store
      # failures are swallowed, as in `OutOfBand.record`: an unrecorded plant costs one missed
      # finding.
      def self.record(store : Store, rule_id : String, params : Array(Active::Param),
                      host : String, flow_id : Int64?) : Nil
        marks = params.compact_map do |p|
          {p.canary, p.location, p.name.scrub[0, NAME_MAX]} if p.minted && Miner::Canary.shaped?(p.canary)
        end
        store.insert_probe_planted(marks, rule_id, host, (flow_id && flow_id > 0) ? flow_id : nil)
      rescue DB::Error | SQLite3::Exception
      end

      def self.lookup(store : Store, max_age : Time::Span? = Store::PROBE_PLANTED_MAX_AGE) : Lookup
        ->(tokens : Array(String)) { store.probe_planted(tokens, max_age) }
      end
    end
  end
end
