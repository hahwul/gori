require "base64"
require "json"
require "./rule"

module Gori
  module Probe
    module Passive
      # A signed upload policy that allows more than the upload it was made for (category "infoleak").
      # For an upload straight from the browser, a server hands the page a policy: a base64 JSON document
      # that says which key, type and ACL the storage takes, with a signature. Amazon S3, Google Cloud
      # Storage and Alibaba OSS share the format. Whoever gets the policy may upload anything it allows
      # until it expires, so its conditions are the only check there is:
      #   * High: `$key` may start with anything, so any object of the bucket can be written, one that
      #     other users are served included;
      #   * Low: the key is bound, but the type may be HTML and the object is public: a page of the
      #     attacker's on the host of the storage.
      #
      # S3 and Google refuse a form field that no condition names. OSS takes it, so there a policy without
      # a condition on the key, as in its samples, is open too.
      #
      # Not reported: a policy that has expired or does not say when it does, one whose prefix every user shares (`uploads/`), and a
      # type or an ACL left open without the other. A bucket that holds nothing but uploads is found too:
      # one user can overwrite the files of the others there.
      #
      # Evidence is the bucket and what is open, never the signature.
      class UploadPolicyOpen < Rule
        def info : RuleInfo
          RuleInfo.new("upload_policy_open", "Over-permissive upload policy",
            "Flags a signed upload policy (S3, Google Cloud Storage, OSS) that lets its holder write any object of the bucket, or publish HTML.",
            Category::INFOLEAK)
        end

        # A base64 text that opens as `{"`, `{ ` or `{` and a line break do, behind the name of a policy:
        # a JSON member, a script's variable, or an input's `name` ahead of its `value`. An input may have
        # them the other way round.
        class_getter value_first : Regex do
          Utf8.tolerant(/\bvalue\s?=\s?["'](e(?:yJ|yA|wo|w0)[A-Za-z0-9+\/=]{80,8192}+)["'][^<>]{0,80}?\bname\s?=\s?["']?[Pp]olicy\b/)
        end
        class_getter policy : Regex do
          Utf8.tolerant(/olic[yY][\w\-]{0,20}+\\?["'&]?[^<>{}]{0,80}?["'=;](e(?:yJ|yA|wo|w0)[A-Za-z0-9+\/=\\]{80,8192})/)
        end

        MAX_POLICIES = 8

        PUBLIC_ACLS = {"public-read", "public-read-write"}
        ACL_FIELDS  = {"acl", "x-oss-object-acl"}
        # What a page or an answer with an OSS policy names beside it.
        class_getter oss : Regex { Utf8.tolerant(/OSSAccessKeyId|(?<![a-z])accessid|x-oss-|aliyuncs\.com/i) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response && (text = ctx.client_body_text || ctx.body_text) && ctx.sieve.may?(UploadPolicyOpen.policy)
          {UploadPolicyOpen.policy, UploadPolicyOpen.value_first}.each do |pattern|
            next if pattern.same?(UploadPolicyOpen.value_first) && !ctx.html?
            seen = 0
            text.scan(pattern) do |m|
              judge(ctx, acc, m[1], text)
              break if (seen += 1) >= MAX_POLICIES
            end
          end
        end

        private def judge(ctx : Context, acc : Array(Detection), encoded : String, text : String) : Nil
          policy = Policy.read(encoded) || return
          return if policy.expired?(ctx.answered_at)
          public_acl = PUBLIC_ACLS.find { |acl| ACL_FIELDS.any? { |field| policy.allows?(field, acl) } }
          severity, found = if policy.open?("key") || (!policy.names?("key") && UploadPolicyOpen.oss.matches?(text))
                              {Store::Severity::High, "any key"}
                            elsif public_acl && policy.allows?("content-type", "text/html")
                              {Store::Severity::Low, "HTML"}
                            else
                              return
                            end
          bucket = policy.exact("bucket").try { |name| "bucket #{evidence_text(name, 63)}: " }
          evidence = "#{bucket}#{found}#{" (#{public_acl})" if public_acl}"
          return if acc.any? { |d| d.code == "upload_policy_open" && d.evidence == evidence }
          acc << Detection.new("upload_policy_open", Category::INFOLEAK, ctx.host, ctx.url,
            "Upload policy allows more than one upload", severity, evidence, ctx.fid)
        end

        # The conditions of one policy, by the name of the form field in lower case.
        class Policy
          # `prefix`: the field must start with `value`. Else it must be `value`.
          record Condition, value : String, prefix : Bool

          def initialize(@expiration : Time, @conditions : Hash(String, Array(Condition)))
          end

          def self.read(encoded : String) : Policy?
            plain = encoded.gsub(/\\u00(2[bB]|2[fF]|3[dD])/) { $~[1].to_i(16).unsafe_chr.to_s }.gsub("\\n", "").delete('\\')
            root = JSON.parse(Base64.decode_string(plain).scrub).as_h? || return
            list = root["conditions"]?.try(&.as_a?) || return
            time = root["expiration"]?.try(&.as_s?).try { |value| parse_time(value) } || return
            conditions = {} of String => Array(Condition)
            list.first(64).each { |entry| add(conditions, entry) }
            new(time, conditions)
          rescue Base64::Error | JSON::ParseException
            nil
          end

          private def self.add(conditions : Hash(String, Array(Condition)), entry : JSON::Any) : Nil
            if pairs = entry.as_h?
              pairs.each { |name, value| (conditions[name.downcase] ||= [] of Condition) << Condition.new(text_of(value), false) }
            elsif (parts = entry.as_a?) && parts.size == 3 && (field = parts[1].as_s?) && field.starts_with?('$')
              case parts[0].as_s?.try(&.downcase)
              when "starts-with" then (conditions[field.lchop.downcase] ||= [] of Condition) << Condition.new(text_of(parts[2]), true)
              when "eq", "in"    then (conditions[field.lchop.downcase] ||= [] of Condition) << Condition.new(text_of(parts[2]), false)
              end
            end
          end

          private def self.text_of(value : JSON::Any) : String
            value.as_s? || value.to_json
          end

          private def self.parse_time(value : String) : Time?
            Time.parse_rfc3339(value)
          rescue Time::Format::Error | Time::Location::InvalidTimezoneOffsetError | ArgumentError
            nil
          end

          def expired?(at : Time) : Bool
            @expiration < at
          end

          def names?(field : String) : Bool
            @conditions.has_key?(field)
          end

          # The field has conditions, and none of them says anything.
          def open?(field : String) : Bool
            list = @conditions[field]? || return false
            list.all? { |condition| condition.prefix && condition.value.empty? }
          end

          def allows?(field : String, value : String) : Bool
            list = @conditions[field]? || return false
            list.all? { |condition| condition.prefix ? value.starts_with?(condition.value) : value == condition.value }
          end

          def exact(field : String) : String?
            @conditions[field]?.try(&.find { |condition| !condition.prefix }).try(&.value).try(&.presence)
          end
        end
      end
    end
  end
end
