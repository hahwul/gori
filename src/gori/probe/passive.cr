require "./issue"
require "./passive/context"
require "./passive/rule"
require "./passive/repeats"
require "./passive/tech"
require "./passive/secret_in_url"
require "./passive/referer_credentials"
require "./passive/security_headers"
require "./passive/mime_confusion"
require "./passive/cacheable_api"
require "./passive/cookies"
require "./passive/cors"
require "./passive/body_leaks"
require "./passive/auth"
require "./passive/graphql"
require "./passive/jwt"
require "./passive/sourcemap"
require "./passive/sri"
require "./passive/directory_listing"
require "./passive/exposed_config"
require "./passive/serialized_object"
require "./passive/debug_mode_exposed"
require "./passive/subdomain_takeover"
require "./passive/cleartext_credentials"
require "./passive/shared_cache"
require "./passive/internal_host_leak"
require "./passive/ws_payloads"
require "./passive/websocket_origin"
require "./passive/secrets"
require "./passive/js_scan"
require "./passive/js_front"
require "./passive/js_sinks"
require "./passive/dom_xss"
require "./passive/dom_clobbering"
require "./passive/prototype_pollution"
require "./passive/post_message"
require "./passive/cspt"
require "./passive/api_docs_exposed"
require "./passive/session_id_in_url"
require "./passive/open_cross_domain_policy"
require "./passive/bare_lf_response"
require "./passive/oauth"
require "./passive/llm_prompt_injection"
require "./passive/jsonp"
require "./passive/cloud_bucket_listing"
require "./passive/password_hash_exposed"
require "./passive/graphql_suggestions"
require "./passive/vulnerable_js_library"
require "./passive/ntlm_info_leak"
require "./passive/https_downgrade_redirect"
require "./passive/sql_in_param"
require "./passive/ops_endpoint"
require "./passive/source_code_disclosed"
require "./passive/weak_signing_secret"
require "./passive/second_order_reflection"
require "./passive/auth_secret_in_response"
require "./passive/redirect_body_leak"
require "./passive/baas_anonymous_read"
require "./passive/session_cookie_in_body"
require "./passive/azure_sas_overbroad"
require "./passive/oauth_client_secret"
require "./passive/ai_endpoints"
require "./passive/upload_policy_open"
require "./passive/predictable_token"
require "./passive/orm_filter_param"
require "./passive/saml_weak_assertion"
require "./passive/client_state_unsigned"
require "./passive/session_not_rotated"
require "./passive/credential_to_third_party"
require "./passive/password_value_in_form"
require "./passive/error_lists_fields"
require "./passive/jwt_expired_accepted"
require "./passive/reset_link_from_client"
require "./passive/internal_address_in_param"
require "./passive/html_render_input"
require "./passive/client_decides"
require "./passive/search_dsl_in_param"
require "./passive/client_identity_param"
require "./passive/image_gps_metadata"
require "./passive/account_role_param"
require "./passive/signed_url_client_key"
require "./passive/sql_order_in_param"
require "./passive/template_in_param"
require "./passive/social_login_unverified"
require "./passive/personal_data_anonymous"
require "./passive/crypto_key_in_js"
require "./custom_rule"

module Gori
  module Probe
    # Zero-request passive checks over a single captured flow. Pure: depends only on the codec,
    # the body decoder, and the protocol detectors — no Store/Scope/TUI. Each check is a self-
    # contained `Passive::Rule` in its own file under `passive/`; `analyze` parses the flow once
    # (Context) and runs every registered rule, returning the raw Detections. The analyzer folds
    # them into grouped Store::ProbeIssue rows.
    #
    # To add a check: drop a new `Rule` subclass in `passive/` and append it to RULES.
    module Passive
      RULES = [
        Tech.new,
        SecretInUrl.new,
        RefererCredentials.new,
        SecurityHeaders.new,
        MimeConfusion.new,
        CacheableApi.new,
        Cookies.new,
        Cors.new,
        BodyLeaks.new,
        Auth.new,
        GraphqlIntrospection.new,
        JwtWeaknesses.new,
        SourceMap.new,
        Sri.new,
        DirectoryListing.new,
        ExposedConfig.new,
        SerializedObject.new,
        DebugModeExposed.new,
        SubdomainTakeover.new,
        CleartextCredentials.new,
        SharedCache.new,
        InternalHostLeak.new,
        WsPayloads.new,
        WebSocketOrigin.new,
        DomXss.new,
        DomClobbering.new,
        PrototypePollution.new,
        PostMessage.new,
        Cspt.new,
        ApiDocsExposed.new,
        SessionIdInUrl.new,
        OpenCrossDomainPolicy.new,
        BareLfResponse.new,
        OAuthAuthorization.new,
        LlmPromptInjection.new,
        Jsonp.new,
        CloudBucketListing.new,
        PasswordHashExposed.new,
        GraphqlSuggestions.new,
        VulnerableJsLibrary.new,
        NtlmInfoLeak.new,
        HttpsDowngradeRedirect.new,
        SqlInParam.new,
        OpsEndpoint.new,
        SourceCodeDisclosed.new,
        WeakSigningSecret.new,
        SecondOrderReflection.new,
        AuthSecretInResponse.new,
        RedirectBodyLeak.new,
        BaasAnonymousRead.new,
        SessionCookieInBody.new,
        AzureSasOverbroad.new,
        OAuthClientSecret.new,
        AiEndpoints.new,
        UploadPolicyOpen.new,
        PredictableToken.new,
        OrmFilterParam.new,
        SamlWeakAssertion.new,
        ClientStateUnsigned.new,
        SessionNotRotated.new,
        CredentialToThirdParty.new,
        PasswordValueInForm.new,
        ErrorListsFields.new,
        JwtExpiredAccepted.new,
        ResetLinkFromClient.new,
        InternalAddressInParam.new,
        HtmlRenderInput.new,
        ClientDecides.new,
        SearchDslInParam.new,
        ClientIdentityParam.new,
        ImageGpsMetadata.new,
        AccountRoleParam.new,
        SignedUrlClientKey.new,
        SqlOrderInParam.new,
        TemplateInParam.new,
        SocialLoginUnverified.new,
        PersonalDataAnonymous.new,
        CryptoKeyInJs.new,
      ] of Rule

      # WS-only subset used when a flow was already fully analyzed and new WebSocket frames arrive.
      WS_RULES = [WsPayloads.new] of Rule

      # Shared read-only defaults so the common no-config call path (CLI / Repeater / tests) never
      # allocates. The analyzer passes its own live sets. Callers MUST NOT mutate these.
      NO_DISABLED = Set(String).new
      NO_CUSTOM   = [] of CustomRule

      # `disabled` records the operator's DEVIATION FROM DEFAULT, not a plain "off" list, so it is
      # read through `Probe.rule_disabled?` — the same helper the active path, the analyzer and the
      # headless scan use. A bare `disabled.includes?` was correct only by accident: membership
      # FLIPS meaning for `DEFAULT_DISABLED_RULES` ids, and today every one of those is an ACTIVE
      # rule, so no passive rule reached the branch where the two disagree. The first default-OFF
      # passive rule would have shipped silently dead for the operator who enabled it.
      # `custom` are the merged global+project user match rules, run after the built-ins.
      # `planted` is the ledger read `SecondOrderReflection` needs; without one it is inert.
      # A SHORT-CIRCUITED flow is refused outright (#511): gori wrote that response itself from
      # a Match&Replace stub, so every passive rule here would be reading the operator's own
      # bytes and reporting them as a property of the target. That is the `probe-rule-fp-review`
      # lesson — a probe that cannot see its own signal must refuse — and it is enforced at BOTH
      # analyze entry points rather than at the callers, because `Analyzer#scan_detail` and
      # `Probe::Scan` reach them by different routes.
      def self.analyze(detail : Store::FlowDetail,
                       ws_messages : Array(Store::WsMessage) = [] of Store::WsMessage,
                       *, disabled : Set(String) = NO_DISABLED,
                       custom : Array(CustomRule) = NO_CUSTOM,
                       planted : Planted::Lookup? = nil) : Array(Detection)
        return [] of Detection if detail.row.short_circuited? || detail.row.probe_proof?
        ctx = Context.new(detail, ws_messages, planted)
        acc = [] of Detection
        # Per-RULE containment, matching `Active.analyze`. Without it one rule raising on a
        # hostile body (a regex PCRE2 refuses, an unexpected shape) discarded the findings of
        # every rule after it in the list — the flow's whole scan was lost to one bad rule,
        # and which rules survived depended on their order. The raise was caught a layer up
        # (`Probe::Scan`, `supervise`), so this changes no crash behaviour; it changes how
        # much of the scan survives.
        key = Repeats.key(ctx, disabled)
        if key && (known = Repeats.find(key, ctx))
          recall(ctx, acc, known, disabled)
        else
          run(ctx, acc, key, disabled)
        end
        custom.each do |r|
          r.check(ctx, acc)
        rescue ex
          Log.debug(exception: ex) { "custom passive rule failed on flow #{detail.row.id}" }
        end
        acc
      ensure
        ctx.try(&.release)
      end

      private def self.run(ctx : Context, acc : Array(Detection), key : Repeats::Key?, disabled : Set(String)) : Nil
        found = Repeats::Findings.new if key
        RULES.each_with_index do |r, i|
          next if Probe.rule_disabled?(r.info.id, disabled)
          before = acc.size
          begin
            r.check(ctx, acc)
          rescue ex
            found = nil
            Log.debug(exception: ex) { "passive rule #{r.info.id} failed on flow #{ctx.row.id}" }
          end
          (before...acc.size).each { |k| found << {i, acc[k]} } if found && !r.each_time?
        end
        Repeats.keep(key, found, ctx) if key && found && !ctx.once?
      end

      # `run` of an exchange that was scanned before: its findings then, in the order of the rules, and those
      # that the rest of the rules have now.
      private def self.recall(ctx : Context, acc : Array(Detection), known : Repeats::Findings, disabled : Set(String)) : Nil
        RULES.each_with_index do |r, i|
          next if Probe.rule_disabled?(r.info.id, disabled)
          if r.each_time?
            r.check(ctx, acc)
          else
            known.each { |(rule, d)| acc << d if rule == i }
          end
        rescue ex
          Log.debug(exception: ex) { "passive rule #{r.info.id} failed on flow #{ctx.row.id}" }
        end
      end

      # Re-scan only WebSocket text payloads (cheap path for post-101 message events). Custom rules
      # are HTTP-only, so only the (single) WS built-in participates, gated by the disabled set.
      def self.analyze_ws(detail : Store::FlowDetail,
                          ws_messages : Array(Store::WsMessage),
                          *, disabled : Set(String) = NO_DISABLED) : Array(Detection)
        return [] of Detection if ws_messages.empty? || detail.row.short_circuited?
        ctx = Context.new(detail, ws_messages)
        acc = [] of Detection
        WS_RULES.each { |r| r.check(ctx, acc) unless Probe.rule_disabled?(r.info.id, disabled) }
        acc
      end
    end
  end
end
