require "./exposed_files"

module Gori
  module Probe
    module Active
      # The active complement of the passive `ops_endpoint_exposed` rule: once per origin, an
      # anonymous GET for `/metrics`, `/actuator` and `/debug/pprof/`, each accepted only when the
      # body has that endpoint's own format (`Passive::OpsEndpoint.kind`) on a 2xx. A random-path
      # control goes first, and an origin whose control already carries any of the formats is not
      # telling paths apart, so every hit is dropped. Findings fold into `ops_endpoint_exposed`.
      #
      # Only index pages are asked for: never a heap dump or a CPU profile, which make the target
      # do real work and can run to hundreds of megabytes. Apache `server-status` stays with
      # `exposed_files_active`, which asked for it before this rule existed.
      #
      # Same plan, seeding and control as `exposed_files_active`; only the targets differ.
      class OpsEndpoints < ExposedFiles
        OPS_TARGETS = [
          Target.new("/metrics", Passive::OpsEndpoint::PROMETHEUS.label, Passive::OpsEndpoint::PROMETHEUS),
          Target.new("/actuator", Passive::OpsEndpoint::ACTUATOR.label, Passive::OpsEndpoint::ACTUATOR),
          Target.new("/debug/pprof/", Passive::OpsEndpoint::PPROF.label, Passive::OpsEndpoint::PPROF),
        ]

        def info : RuleInfo
          RuleInfo.new("ops_endpoints_active", "Operations endpoints (active)",
            "Requests /metrics, /actuator and /debug/pprof/ once per origin; confirms each by its " \
            "output format against a random-path control.",
            Category::INFOLEAK)
        end

        def targets : Array(Target)
          OPS_TARGETS
        end
      end
    end
  end
end
