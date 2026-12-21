require "json"
require "../../cache_poisoning"
require "../../authorize/engine"
require "../../host_overrides"

module Gori
  module MCP
    class Tools
      # --- cache_poisoning_check (web cache poisoning, synchronous) ------------
      #
      # The MCP adapter for `Gori::CachePoisoning` (#2272), shaped like `cache_deception_check`:
      # synchronous, the Authorize engine's scope-gated sender, and the strict Layer-1 gate.
      @[Tool("cache_poisoning_check", gated: true, agent_action: true, requires: ["get_flow"], permission: "send", feature: "authorize")]
      private def cache_poisoning_check(h) : Result
        flow_id = required_id(h, "flow_id")
        inputs = [] of CachePoisoning::Input
        {"headers" => ->CachePoisoning::Input.header(String), "params" => ->CachePoisoning::Input.param(String)}.each do |key, parse|
          str_list(h, key).each do |spec|
            parsed = parse.call(spec)
            return err(parsed, "INVALID_ARGUMENT", field: key) if parsed.is_a?(String)
            inputs << parsed
          end
        end
        return err("name at least one input in `headers` or `params`", "INVALID_ARGUMENT", field: "headers") if inputs.empty?

        detail = store.get_flow(flow_id)
        return not_found("no flow with id #{flow_id}") unless detail
        if reason = CachePoisoning.skip_reason(detail, bool_arg(h, "unsafe_methods", false))
          return err("flow #{flow_id} cannot be checked: #{Authorize::Passive.reason_label(reason)}" \
                     "#{reason == :unsafe_method ? " (pass unsafe_methods:true to replay it anyway — its side effect runs twice, then up to four times per input)" : ""}",
            "INVALID_ARGUMENT", field: "flow_id")
        end

        ob = outbound(bool_arg(h, "allow_unscoped", false))
        row = detail.row
        sc = ob.check_request(row.scheme, row.host, row.target, row.port)
        if sc.blocked?
          ob.close
          return scope_blocked(sc)
        end

        timeout = fuzz_timeout(h) || Authorize::ACTIVE_TIMEOUT
        verify = bool_arg(h, "verify", true) && @verify_upstream
        engine = Authorize::Engine.live(ob, verify, timeout, overrides: HostOverrides.load(store))
        report =
          begin
            CachePoisoning.check(engine, detail, inputs, -> { cancelled? })
          rescue ex : Gori::Error
            return err("cache-poisoning check failed: #{ex.message}", "INVALID_ARGUMENT")
          rescue ex
            return err("cache-poisoning check failed: #{ex.message}", "INTERNAL")
          ensure
            ob.close
          end
        return err("cache-poisoning check produced no result", "INTERNAL") unless report
        CachePoisoning.record_planted(store, report, row.host)

        Log.info { "cache_poisoning_check flow=#{flow_id} poisoned=#{report.poisoned?} sent=#{report.sent_count}" }
        Result.new(cache_poisoning_json(report))
      end

      private def cache_poisoning_json(report : CachePoisoning::Report) : String
        JSON.build do |j|
          j.object do
            j.field "flow_id", report.flow_id
            j.field "method", Serialize.text(report.method)
            j.field "url", Serialize.text(report.url)
            j.field "poisoned", report.poisoned?
            j.field "buster_keyed", report.buster_keyed
            j.field "partial", true if report.partial?
            emit_poisoning_trial(j, "preflight", report.preflight)
            report.blocked_reason.try { |r| j.field "blocked_reason", Serialize.text(r) }
            j.field "sent", report.sent_count
            j.field "inputs" do
              j.array do
                report.results.each do |r|
                  j.object do
                    j.field "kind", r.input.kind.header? ? "header" : "param"
                    j.field "name", Serialize.text(r.input.name)
                    j.field "value", Serialize.text(r.input.template)
                    j.field "canary", r.canary
                    j.field "verdict", r.verdict.label
                    j.field "poisoned", r.verdict.poisoned?
                    j.field "probe_cache", r.probe_cache.token
                    emit_poisoning_trial(j, "poison", r.poison)
                    emit_poisoning_trial(j, "probe", r.probe)
                    emit_poisoning_trial(j, "control", r.control)
                    emit_poisoning_trial(j, "anonymous", r.anonymous)
                    j.field "note", cache_poisoning_note(r, report)
                  end
                end
              end
            end
          end
        end
      end

      private def emit_poisoning_trial(j : JSON::Builder, name : String, trial : Authorize::Trial?) : Nil
        return unless trial
        j.field name do
          j.object do
            j.field "status", trial.summary.status
            j.field "size", trial.summary.size # decoded body size
            j.field "cache", CacheStatus.classify(trial.response_head).token
            trial.summary.error.try { |e| j.field "error", Serialize.text(e) }
          end
        end
      end

      private def cache_poisoning_note(result : CachePoisoning::InputResult, report : CachePoisoning::Report) : String
        case result.verdict
        in .poisoned?
          "the canary came back on a request that never sent it, and not under a new cache buster: " \
          "the cache stored the response this unkeyed input changed. The poisoned entry is under " \
          "gori's own buster; confirm what the reflection can do (a script src, a redirect) before " \
          "reporting."
        in .reflected?
          "the response reflected the input, but a request without it did not get the canary: the " \
          "input is part of the cache key, or the response was not cached."
        in .clean?
          "the response did not carry the canary, so this input did not change it."
        in .review?
          if result.canary.nil?
            "not sent: a fresh cache buster drew a cache hit, so the buster is not part of the " \
            "cache key and an injection would reach the entry real users get. Nothing was injected."
          elsif result.fresh_buster_hit?
            "this input WAS sent, and its poison or control send drew a cache hit under a fresh " \
            "buster: the buster is not part of the cache key, so the result proves nothing and the " \
            "remaining inputs were not sent. Check the live URL for the canary."
          elsif result.anonymous
            "the captured session was served the poisoned entry, but the same request without " \
            "Cookie/Authorization was not: the entry is tied to that session, or the page needs it. " \
            "Not a shared-cache poisoning as measured."
          else
            "the control under a new cache buster carried the canary too, so the reflection is not " \
            "tied to this cache entry (server-side state, or a cache that ignores the buster): judge it."
          end
        in .blocked?
          "gori refused the send (#{report.blocked_reason || "Sandbox / an exclude rule"}) — nothing was measured."
        in .errored?
          "a send failed — the check proved nothing for this input."
        end
      end

      private def list_cache_poisoning_tools(j : JSON::Builder) : Nil
        return unless @allow_actions

        tool j, "cache_poisoning_check",
          "Test one captured flow for WEB CACHE POISONING through inputs you name (usually " \
          "mine_results findings). Each input is sent with a unique canary under a fresh cache " \
          "buster, then the same buster is requested WITHOUT it: the canary served back, and absent " \
          "under a new buster, is `verdict:poisoned`. `reflected` = echoed but keyed or not cached, " \
          "`clean` = not echoed, `review` = the control carried it too or (with `buster_keyed:false`) " \
          "a fresh buster drew a cache hit so nothing was injected. A value must contain " \
          "{canary} and defaults to it. `buster_keyed:null` = no cache signal, so an ignored buster " \
          "cannot be ruled out. ACTIVE: 2 preflights plus up to 4 requests per input (the 4th re-probes without Cookie/Authorization when the capture has them), " \
          "GET/HEAD/OPTIONS only unless unsafe_methods:true." do |s|
          s.field "flow_id", intprop("captured flow id to check (from list_history)"), required: true
          s.field "headers", arr_or_str_prop("headers to test: \"NAME\" or \"NAME: VALUE\", VALUE containing {canary}")
          s.field "params", arr_or_str_prop("query params to test: \"NAME\" or \"NAME=VALUE\", VALUE containing {canary}")
          s.field "unsafe_methods", boolprop("also check a non-GET/HEAD/OPTIONS flow: its side effect runs twice, then up to four times per input")
          s.field "verify", boolprop("verify upstream TLS certificates (default true)")
          s.field "timeout_ms", intprop("per-request connect + idle timeout in ms (default 15000)")
          s.field "allow_unscoped", boolprop("check outside the configured scope, or when none is configured (else refused)")
        end
      end
    end
  end
end
