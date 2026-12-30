require "./rule"
require "./account_step"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # A validation error that lists what the server would have taken (category "infoleak"): the fields of
      # the model behind the endpoint, or every value of an enum. Send one wrong name and Jackson answers
      # with `(9 known properties: "email", "role", "creditLimit"…`, which is the list to try for mass
      # assignment, whatever the documentation leaves out. `graphql_field_suggestions` is the same for a
      # GraphQL schema.
      #
      # Only the fixed wording of a framework counts, in an answer that is an error. Low for a list of
      # fields, and for one with a role or another right in it. Info for any other list of values: `asc` and
      # `desc` are no secret.
      #
      # Evidence is the framework and the first names of the list.
      class ErrorListsFields < Rule
        def info : RuleInfo
          RuleInfo.new("error_lists_fields", "Validation error lists fields or values",
            "Flags a framework's validation error that lists the model's fields or an enum's values (Jackson, Django, class-validator, Zod, Joi, Pydantic, Symfony).",
            Category::INFOLEAK)
        end

        # One wording: who writes it, whether the list is of fields, and the words right before the list.
        record Wording, label : String, fields : Bool, lead : Regex

        class_getter wordings : Array(Wording) do
          {
            # UnrecognizedPropertyException, com.fasterxml.jackson.databind
            {"Jackson", true, /\bknown properties: /},
            {"Jackson enum", false, /values accepted for Enum class: ?\[/},
            # FieldError, django/db/models/sql/query.py
            {"Django", true, /into field\. Choices are: /},
            # OptionsResolver
            {"Symfony", true, /[Dd]efined options are: /},
            # class-validator and yup word it alike.
            {"class-validator or yup", false, /(?<!not )be one of the following values: /},
            {"Zod", false, /Invalid (?:enum|discriminator) value\. Expected /},
            {"Zod", false, /Invalid option: expected one of /},
            {"Joi", false, /(?:"|&quot;) must be one of \[/},
            # Joi with `errors: {wrap: {label: false}}`, and others: the whole message, and not about a header.
            {"validator", false, /"(?!(?:content-type|accept|origin)\b)[\w$.\[\]]{1,64}+ must be one of \[/i},
            {"Pydantic", false, /Input should be (?=['&\\])/},
            {"Pydantic", false, /; permitted: /},
            {"ajv", false, /"allowedValues"\s{0,8}:\s{0,8}\[/},
            {"express-openapi-validator", false, /\bequal to one of the allowed values: /},
          }.map { |(label, fields, lead)| Wording.new(label, fields, Utf8.tolerant(lead)) }.to_a
        end

        # Where the message ends: with the JSON string it is in, its line, its tag or its bracket.
        class_getter end_of_string : Regex { Utf8.tolerant(/(?<!\\)"|\\+[nr]|[<\r\n\]]/) }
        class_getter end_of_line : Regex { Utf8.tolerant(/[<\r\n\]]/) }
        class_getter between : Regex { Utf8.tolerant(/,|\||\bor\b/) }
        class_getter quote : Regex { Utf8.tolerant(/\\*["']|&quot;|&#(?:39|34|x27);|`/) }
        # `creditLimit`, `users:read`, `Team Lead`.
        class_getter identifier : Regex { Utf8.tolerant(/\A(?:[A-Za-z_](?:[\w.\-:\/]{0,62}\w)?|[A-Z][a-z]{1,31}(?: [A-Z][a-z]{1,31}){1,2})\z/) }
        class_getter number : Regex { /\A-?[\d.]*\z/ }

        # Wordings whose list ends with a bracket, so an odd value in it is only that; and ones that quote each.
        BRACKETED = {"Jackson enum", "Joi", "validator", "ajv"}
        QUOTED    = {"Zod", "Pydantic"}

        # Words of a value that is a right to have.
        RIGHTS = Set{"role", "roles", "admin", "admins", "administrator", "superadmin", "sysadmin", "staff", "superuser", "owner",
                     "moderator", "permission", "permissions", "privilege", "privileges", "privileged"}
        # A field worth trying first, though no right.
        class_getter first : Regex { /credit|balance|verified|is_?active|tenant/i }

        MAX_HITS  =   16
        MAX_LIST  = 2048
        MAX_NAMES =    6

        # The names of one message: the rights in them, and all of them.
        record Listed, wording : Wording, rights : Array(String), names : Array(String) do
          def severity : Store::Severity
            wording.fields || !rights.empty? ? Store::Severity::Low : Store::Severity::Info
          end
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && resp.status >= 400
          return unless text = ctx.body_text
          best = nil.as(Listed?)
          each_list(ctx, text) do |listed|
            best = listed if best.nil? || listed.severity > best.severity || (best.rights.empty? && !listed.rights.empty?)
          end
          return unless best
          names = (best.rights + best.names.select { |name| ErrorListsFields.first.matches?(name) } + best.names).uniq!
          acc << Detection.new("error_lists_fields", Category::INFOLEAK, ctx.host, ctx.url,
            best.wording.fields ? "Error message lists the fields of a model" : "Error message lists the accepted values", best.severity,
            "#{best.wording.label}: #{names.first(MAX_NAMES).map { |name| evidence_text(name) }.join("/")}", ctx.fid)
        end

        # Every list of two or more names. An API reports several fields in one answer.
        private def each_list(ctx : Context, text : String, & : Listed ->) : Nil
          ErrorListsFields.wordings.each do |wording|
            left = MAX_HITS
            text.scan(wording.lead) do |m|
              break if (left -= 1) < 0
              names = names(text.byte_slice(m.byte_end, MAX_LIST).scrub, ctx, wording)
              yield Listed.new(wording, names.select { |name| right?(name) }, names) if names.size > 1
            end
          end
        end

        # `ROLE_ADMIN` and `isStaff`, not `administrative_area`.
        private def right?(name : String) : Bool
          name.downcase == "root" || AccountStep.words(name).any? { |word| RIGHTS.includes?(word) }
        end

        # The names up to the end of the list. What follows one may be the value that was sent
        # (`, received 'hunter22'`).
        private def names(list : String, ctx : Context, wording : Wording) : Array(String)
          found = [] of String
          list.partition(ending(ctx, wording))[0].split(ErrorListsFields.between) do |item|
            # `'admin' [type=enum, input_value=…`
            name, note, _ = item.gsub(ErrorListsFields.quote, "").strip.partition(/ [\[(]/)
            name = name.rstrip('.')
            if name?(name, item.lstrip, wording)
              found << name
            elsif !ErrorListsFields.number.matches?(name) && !BRACKETED.includes?(wording.label)
              break
            end
            break unless note.empty?
          end
          found
        end

        private def name?(name : String, item : String, wording : Wording) : Bool
          return false unless ErrorListsFields.identifier.matches?(name)
          !name.includes?(' ') || !QUOTED.includes?(wording.label) || ErrorListsFields.quote.match_at_byte_index(item, 0).try(&.begin) == 0
        end

        private def ending(ctx : Context, wording : Wording) : Regex | String
          # ajv's list is JSON itself.
          return "]" if wording.label == "ajv"
          Gori::MediaType.json_document?(ctx.content_type) ? ErrorListsFields.end_of_string : ErrorListsFields.end_of_line
        end
      end
    end
  end
end
