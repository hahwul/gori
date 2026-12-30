module Gori
  # Where a stored flow CAME FROM — which gori tool put the request on the wire, through which
  # surface, and (when the tool has one) which of its sessions.
  #
  # History is read as evidence, and until this existed six different producers wrote into
  # `flows` with nothing on the row telling them apart: the capture proxy, MCP `send_request`
  # (whose `record_history` defaults to TRUE), a Discover crawl (on by default), an opt-in
  # `--record-history` fuzz sweep or repeater send, and `import`. A response gori's own Repeater
  # elicited and a response the target's client really received were byte-identical here, which
  # is the same class of problem `short_circuited` (the PROTO column's `STUB`) was added to fix
  # one layer down — except that one is about a response gori FABRICATED, and this one is about
  # a request gori SENT.
  #
  # This module is the single source of truth for the History SRC column's label, the value the
  # QL `src:` filter accepts, and the token on disk — the same contract `Gori::Proto` keeps for
  # the PROTO column. `Proto` gets it for free because its label and its filter value are the
  # same string; here they are NOT (the column has five cells and `repeater` does not fit), so
  # `parse?` accepts BOTH spellings and a spec pins the two tables against the enum. Someone who
  # reads `RPTR` off the screen and types `src:rptr` must get the rows they just looked at.
  module FlowSource
    # The tool that produced the flow. Stored as `#token` in `flows.source` (TEXT).
    #
    # TEXT and not the integer enum value (`FlowState`'s storage), because this vocabulary is
    # open-ended in a way a lifecycle is not — every workbench that learns to record adds a
    # member — and a token keeps a `sqlite3` dump, a HAR comment and an MCP payload readable
    # without a lookup table. It also survives a reordering of the enum, which an integer does
    # not.
    enum Kind
      # The capture proxy relayed a client's request. The one member whose request did not
      # originate inside gori at all.
      Proxy
      Repeater
      Fuzzer
      Miner
      Sequencer
      Discover
      Authorize
      Probe
      # An issue's retest (#1036) replaying its Repeater steps in order. Its own member and
      # not `Repeater`, because the two answer different questions about the SAME bytes: a
      # `repeater` row is a request an operator drove by hand, a `retest` row is one step of
      # a check gori ran to decide whether a finding is still there. A report reads the
      # difference, and `source_ref` carries `issue #N step M` so the row names WHICH check.
      Retest
      # A session slot's refresh (#1233) replaying its Repeater steps to re-authenticate the
      # slot — by hand, or on its own before a send when the slot's policy said the token was
      # about to expire. Its own member because it is traffic an operator may never have typed
      # at that moment, and "log freely" is the half of the rule that makes that acceptable:
      # `source_ref` carries `slot NAME step N`.
      Refresh
      # A Fuzzer or Miner run's request-time macro (#1350): a saved Repeater session replayed
      # before a candidate to mint a fresh CSRF token or nonce. Its own member for the reason
      # `Refresh` is — it is traffic nobody typed at that moment, so it has to be
      # distinguishable — and not `Refresh`, because the two answer different questions: a
      # `refresh` row re-authenticates a SLOT, a `macro` row belongs to one RUN and is sent as
      # the slot that is active for it, overlay included. `source_ref` carries `macro step N`.
      Macro
      # A Steps run (DESIGN.md §7, 2026-12-23) sending a multi-request flow in order, then again
      # with one thing changed. `active?`, unlike `Macro`: the changed flow is the test.
      # `source_ref` carries `scenario NAME · VARIANT · step N`.
      Steps
      # Read out of a file someone else captured (HAR, Burp, `--urls`, an OpenAPI document).
      # Deliberately NOT `sent_by_gori?`: gori never put these on a wire, and calling them its
      # own traffic would answer "is this evidence about the target?" the wrong way.
      Import

      # The stored + QL spelling. Every member is one word, so this is its lowercase name.
      def token : String
        KIND_TOKENS[self]? || to_s.underscore
      end

      # The History SRC column's tag. At most 5 cells — the column is fixed-width, and the
      # widths are pinned by a spec.
      #
      # An exhaustive `case` and not a lookup table with a fallback: a member added without a
      # tag must be a compile error, not a row that silently renders as `PROXY`. (`RulePart#badge`
      # makes the same argument for the same reason.)
      def label : String
        case self
        in Proxy     then "PROXY"
        in Repeater  then "RPTR"
        in Fuzzer    then "FUZZ"
        in Miner     then "MINER"
        in Sequencer then "SEQ"
        in Discover  then "CRAWL"
        in Authorize then "AUTHZ"
        in Probe     then "PROBE"
        in Retest    then "RTEST"
        in Refresh   then "RFRSH"
        in Macro     then "MACRO"
        in Steps     then "STEPS"
        in Import    then "IMPRT"
        end
      end

      # Did gori itself put this request on the wire?
      #
      # Three-way, not two: `Proxy` is the client's traffic, `Import` is someone else's capture,
      # and everything between is gori's. `src:gori` compiles from this predicate, so a new
      # member joins that filter by existing rather than by remembering to edit a SQL string.
      def sent_by_gori? : Bool
        case self
        in Proxy, Import then false
        in Repeater, Fuzzer, Miner, Sequencer, Discover, Authorize, Probe, Retest, Refresh, Macro, Steps
          true
        end
      end

      # Did this flow TEST the endpoint it was sent to? The sitemap's coverage (`touched_by`,
      # `untested`) counts only these.
      #
      # Narrower than `sent_by_gori?`: a Discover crawl maps an endpoint without attacking it,
      # and a `Refresh` or `Macro` replay only re-authenticates or mints a token on the way to
      # the request that does. Counting them would mark a login page "tested" because a slot
      # refreshed against it.
      def active? : Bool
        case self
        in Repeater, Fuzzer, Miner, Sequencer, Authorize, Probe, Retest, Steps then true
        in Proxy, Import, Discover, Refresh, Macro                             then false
        end
      end

      # The `active?` members, in declaration order.
      def self.active : Array(Kind)
        values.select(&.active?)
      end

      # Does the surface that produced this flow ALREADY run its own explicit passive scan on
      # the very same send?
      #
      # This is NOT `sent_by_gori?`, and the difference is the whole point. `Probe::Analyzer`'s
      # passive feed must skip a flow only when skipping it loses NOTHING — i.e. when some
      # surface hands the identical response to `scan_detail` by hand. Filtering the feed on
      # "gori sent it" instead switched passive scanning OFF for five workbenches that have no
      # such call, so a Discover crawl produced zero passive findings: no leaked secret, no
      # missing security header, no `Alt-Svc` h3 notice, no cookie-flag finding, across the
      # whole crawl.
      #
      # Every `true` below is backed by a real call site, and adding one here without adding the
      # call is how the coverage hole comes back:
      #
      #   Repeater — TUI `RepeaterController#probe_scan_repeater` (HTTP and WS) and MCP
      #              `send_request`'s `probe_scan_saved_repeater`. `Repeater` is also the kind
      #              MCP `send_request` records under (the SURFACE column is what separates an
      #              agent's send from the operator's), so both of its producers are covered.
      #   Fuzzer   — TUI `FuzzerController#probe_scan_fuzz_result`, which mirrors the Repeater's
      #              path so a URL only ever visited through the Fuzzer still surfaces findings.
      #
      # Everything else is `false` because a `grep` for `scan_detail` / `Passive.analyze` finds
      # NO caller for it. `Proxy` never had one (it is the feed's whole reason to exist) and
      # `Import` never sent anything at all; `Discover`, `Miner`, `Sequencer` and
      # `Authorize` record flows — or will, the moment they learn to — with nothing else scanning
      # them, so the feed is their ONLY passive coverage. `Probe` is a finding's proof, which
      # the feed skips on its own (`Probe::Proof`).
      #
      # The residue this does not claim to cover, deliberately, because each is a pre-existing
      # narrowness of the explicit call rather than something the feed guard created: the TUI
      # Fuzzer's scan needs the result's bytes retained (`keep_bodies`), and MCP `send_request`
      # only scans when `save` persists a Repeater row. Both under-scan a little; neither
      # double-counts, which is what this predicate exists to prevent.
      def self_scanned? : Bool
        case self
        in Repeater, Fuzzer then true
        in Proxy, Miner, Sequencer, Discover, Authorize, Probe, Retest, Refresh, Macro, Steps, Import
          false
        end
      end

      # Parse a QL `src:` value or a stored token. Accepts the `#token` spelling AND the SRC
      # column's `#label`, case-insensitively — see the module comment for why both.
      def self.parse?(value : String) : Kind?
        KIND_NAMES[value]? || KIND_NAMES[value.downcase]?
      end

      # Every `#token`, in declaration order — the QL value-completion pool and the docs read
      # this rather than spelling the list out again.
      def self.tokens : Array(String)
        values.map(&.token)
      end
    end

    # THE surface this process is. Set once at the entry point (`gori`, `gori run`, `gori mcp`)
    # and read by anything that records who acted — today the #864 event feed.
    #
    # Ambient rather than threaded through, and the shape of the config seam is why: `Scope#add`
    # has 26 construction sites and `HostOverrides.load` 33, and every one of the three surfaces
    # reaches the SAME model object — so a surface passed as an argument would have to be
    # threaded through five model APIs to arrive somewhere the caller already knew. One process
    # is one surface (the MCP server is its own process over stdio), so there is nothing here
    # for two callers to disagree about.
    #
    # `nil` until an entry point sets it: a default would make every un-updated path claim to be
    # a surface it is not, and "not recorded" is the honest answer for a spec harness or a
    # library caller.
    class_property surface : Surface? = nil

    # The gori surface the request was issued from. Stored as `#token` in
    # `flows.source_surface` (TEXT).
    #
    # NULL means "no gori surface originated this" — a proxy capture, where the request came
    # from the client's own program — or, on a row written before the column existed, "not
    # recorded". `flows.source` being NULL is what tells those two apart.
    enum Surface
      Tui
      Cli
      Mcp

      def token : String
        SURFACE_TOKENS[self]? || to_s.underscore
      end

      def self.parse?(value : String) : Surface?
        SURFACE_NAMES[value]? || SURFACE_NAMES[value.downcase]?
      end
    end

    # History reads these for every row. Derive the lookup once from the
    # enum, preserving declaration order if two spellings ever coincide.
    # The reverse projection is just as hot when exporting History rows.
    private KIND_TOKENS    = Kind.values.to_h { |k| {k, k.to_s.underscore} }
    private SURFACE_TOKENS = Surface.values.to_h { |s| {s, s.to_s.underscore} }

    private KIND_NAMES = begin
      names = {} of String => Kind
      KIND_TOKENS.each do |kind, token|
        names[token] ||= kind
        names[kind.label.downcase] ||= kind
      end
      names
    end

    private SURFACE_NAMES = SURFACE_TOKENS.invert
  end
end
