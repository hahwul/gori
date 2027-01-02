require "./rule"
require "./cacheable_api"
require "./client_decides"
require "./sent"

module Gori
  module Probe
    module Passive
      # A sign-up, or a change of one's own profile, that says what its user may do: `"role":"user"` beside
      # the new password, `"isAdmin":false` in a `PUT /me`. The page has a value there that nobody chose, so
      # the server may bind it to the record, and `"role":"admin"` with it (mass assignment). Low.
      #
      # `role` is a job as often as a right, so the value has to be a right (`user`, `ROLE_ADMIN`, `2`), and a
      # form that asks for a company's size or an industry is a survey. Left out are what an administrator
      # fills in for others (an administration page, `/users` with a login, the members of an invitation), a
      # part that the visitor chooses (`buyer` or `seller`, `student` or `teacher`), and a `guest`.
      class AccountRoleParam < Rule
        def info : RuleInfo
          RuleInfo.new("account_role_param", "User's own role in a sign-up or profile request",
            "Flags a sign-up or a change of one's own profile that sends a role or an admin flag (role=user, isAdmin=false).",
            Category::INFOLEAK)
        end

        class_getter gate : Regex { Utf8.tolerant(/role|(?:user|member)_?type|(?:user|access)_?level|admin|super_?user|is_?(?:staff|super|root|moderator)|permission|privilege|authorit/i) }

        # All of these see a name in lower case and without `_`.
        class_getter role : Regex { /\A(?:(?:user|account|member|access|security|auth)?roles?(?:id|name|code|type|key)?|user(?:access)?level)\z/ }
        class_getter kind : Regex { /\A(?:user|member)type\z/ }
        class_getter admin : Regex { /\A(?:is|has)?(?:site|system|global|super)?(?:admin|administrator|superuser)\z|\Aisstaff\z/ }
        class_getter permission : Regex { /\A(?:user)?(?:permissions|privileges|authorit(?:y|ies))\z/ }

        # What a right is called. `member` and `customer` stand in for everybody.
        # With a space in it, or as `Administrator`, it is a job.
        RIGHT = "(?:role[_\\-])?(?:(?:normal|regular|standard|basic|default|registered|authenticated|end|app|site|super|system|global)[_\\-]?)?(?:user|customer|member|subscriber|admin|(?-i:administrator|ADMINISTRATOR)|moderator|root|superuser)(?:[_\\-]?role)?"
        class_getter right : Regex { /\A(?:#{RIGHT})\z/i }
        # Spring's own word for one, and where eGovFrame and those that follow it put it: `authorCode=ROLE_USER`.
        class_getter authority : Regex { /\AROLE_[A-Z][A-Z_]{2,30}\z/ }
        class_getter authority_code : Regex { /\A(?:user|member|mem)?auth(?:or|ority)?(?:cd|code|id|type|grade|level|gb)\z/ }
        class_getter number : Regex { /\A\d{1,3}\z/ }
        class_getter flag : Regex { /\A(?:true|false|0|1|yes|no|y|n|on|off)\z/i }
        class_getter grant : Regex { /\A(?:\*|#{RIGHT}|[\w\-]{1,40}[:.](?:read|write|view|edit|create|update|delete|manage|admin|all|\*)|(?:read|write|manage|delete|view|edit|create|update|list)[_:.\-][\w\-]{1,40})\z/i }

        # Asked of a new customer about their work or their shop. `company` alone is in many a sign-up.
        class_getter survey : Regex { /\A(?:industry|sector|seniority|headline|occupation|profession|department|division|(?:job|work)[a-z]*|position|title|usecases?|goals?|experience(?:level)?|(?:company|team|org|organi[sz]ation)size|(?:employee|staff|team|seat)s?(?:count|number|size)|(?:business|company)type|(?:number|no)of(?:employees|seats)|employees|howdidyouhear[a-z]*|hearaboutus|referralsource|(?:shop|store)(?:name|url|slug))(?:id|code|type)?\z/ }

        # What the user's own record is wrapped in. Anybody else's hangs under a name of theirs, or in a list.
        class_getter own : Regex { /\A(?:users?|accounts?|profile|customer|member|person|data|attributes|input|payload|form|formdata|body|params|request|req|variables|options|metadata|json|fields|values|record|registration|signup|register|command|dto|model|(?:register|registration|signup)(?:input|data|dto|form|request)|(?:new|create|update)?user(?:info|data|details?|profile|input|attributes|metadata|request|dto)?|0)\z/ }

        class_getter identity : Regex { /\A(?:(?:user|account|login|member|customer|primary)?(?:e?mail|emailaddress|username|loginid|phone|phonenumber|mobile|mobilenumber)|login|userid)\z/ }
        class_getter password : Regex { /\A(?:user|new|account|login|plain)?(?:password|passwd|pwd|pass|passphrase)(?:hash|1|confirm(?:ation)?)?\z/ }

        # These see an address, or the name of a GraphQL operation, with its humps taken apart.
        #
        # An account is made here, and nothing else can be.
        class_getter sign_up : Regex { /(?<![a-z])sign-?_?up(?![a-z])|(?<![a-z])(?:auth(?:entication)?|users?|accounts?|members?|customers?|identity)[\/\-_](?:register|registration|join)(?![a-z])|(?<![a-z])regist(?:er|ration)[\-_](?:new-?_?)?(?:users?|accounts?|members?|customers?)(?![a-z])|(?<![a-z])(?:create|open)[\-_](?:new-?_?)?accounts?(?![a-z])/ }
        # Or with a password, and not under the name of a room, a meeting or a game.
        class_getter register : Regex { /(?:\A\/{0,2}|(?:users?|auth)\.|(?:\A|\/)(?:api|rest|web|public|auth|app|local|v\d+|[a-z]{2}(?:-[a-z]{2})?|users?|members?|accounts?|customers?)\/)(?:regist(?:er|ration)|join)(?:\.[a-z]{2,5})?(?=\/|\z)/ }
        class_getter collection : Regex { /\/(?:users?|accounts?|members?|customers?)\/?\z|(?<![a-z])(?:create|add|new)[\-_](?:user|member|customer)\z/ }
        # Something else is registered, or somebody else.
        class_getter other : Regex { /(?<![a-z])(?:invit[a-z]*|newsletters?|subscri[a-z]*|waitlist|beta|events?|devices?|webinars?|push|courses?|tournaments?|domains?|web-?_?hooks?|apps?|clients?|oauth2?|teams?|org(?:s|anizations?)?|workspaces?|tenants?|projects?|companies|employees|subusers?|sub-?_?accounts?|bulk|batch|import|check|exists?|duplicate|(?:re)?send)(?=[\/\-_]|\z)/ }

        # One's own record, at the end of the path.
        class_getter profile : Regex { /\/(?:me|self|my-?_?(?:profile|account|info)|current-?_?user|(?:user|users|account|accounts|member|members|customer|customers|settings|my|api|v\d+)\/(?:profile|current|profile-?_?information)|profile|(?:update|edit|save|change|modify)-?_?(?:my-?_?|own-?_?|user-?_?)?(?:profile|me|my-?_?info)|(?:profile|me)\/(?:update|edit|save))(?:\.[a-z]{2,5})?\/?\z/ }
        class_getter profile_operation : Regex { /(?<![a-z])(?:update|edit|save|change|modify)-?_?(?:me|(?:my|own)-?_?(?:profile|account|info|user)|(?:user-?_?)?profile|current-?_?user|viewer|self)(?![a-z])/ }

        class_getter staff : Regex { /(?:\A|[\/._-])(?:admin(?:istration|istrator)?|back-?office|staff|cms|manager?|moderation)(?:[\/._-]|\z)/i }
        # The short names of a console, which tell only where an account is made: `/mng/member/join.do`.
        class_getter console : Regex { /\/(?:mng|adm|mgmt|sys(?!\/user\/register)(?:tem|admin)?|bos?|superadmin|admin\d+|settings|kanri)(?:\/|\z)|\A(?:mng|adm|mgmt|bos?|sysadmin|superadmin|admin\d+)[.\-]/ }
        # A page on which one person looks after others.
        class_getter others : Regex { /(?:\A|\/)(?:users?|members?|teams?|employees?|staff|people|customers?|accounts|org(?:s|anizations?)?|permissions?|roles?|access(?:-control)?|iam|console)(?:\/|\z)/ }
        # The page of a new visitor: the front page, or where one signs up or in.
        class_getter entrance : Regex { /\A\/?(?:[a-z]{2}(?:-[a-z]{2})?\/?)?\z|(?<![a-z])(?:sign-?_?(?:up|in)|regist[a-z]*|log-?_?in|join|onboard[a-z]*|welcome|auth|checkout|account|my-account|pricing|plans?)(?![a-z])/ }
        # Somebody by a number or an id, and what hangs under them.
        class_getter numbered : Regex { /\/(?:(?!(?:api|rest|version)\/)[a-z][a-z\-]*\/(?:\d+|[0-9a-f]{24}|[0-9a-f]{8}-[0-9a-f\-]{27})|(?:users|members|employees|accounts|customers|people)\/(?!(?:me|self|current|profile|settings|account)\/)[^\/]+)\// }

        MAX_REPORTED = 4

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (app = ctx.app) && app.req.method.in?("POST", "PUT", "PATCH") && Sent.taken?(app)
          return unless (text = app.input_text) && AccountRoleParam.gate.matches?(text)
          found = rights(app.inputs, app.req.headers.has?("Next-Action"))
          return if found.empty? || !(step = step(app)) || Sent.report?(app)
          acc << Detection.new("account_role_param", Category::INFOLEAK, ctx.host, ctx.url, "Client sends its own role #{step}",
            Store::Severity::Low, found.first(MAX_REPORTED).map { |input| evidence_text("#{input.name}=#{input.value} (#{input.where})") }.uniq!.join(", "), ctx.fid)
        end

        # `listed` when a server action of Next.js takes its arguments as a list: `[{"email":…,"role":…}]`.
        private def rights(inputs : Array(Context::Input), listed : Bool) : Array(Context::Input)
          names = inputs.map { |input| Sent.bare(input.name) }
          survey = names.any? { |name| AccountRoleParam.survey.matches?(name) }
          inputs.each_with_index.select do |input, i|
            name = names[i]
            next false if name.empty? || input.where == "query" || !own?(listed ? input.path.lchop("[]") : input.path)
            AccountRoleParam.admin.matches?(name) ? AccountRoleParam.flag.matches?(input.value) : !survey && right?(name, input.value)
          end.map(&.[0]).to_a
        end

        private def right?(name : String, value : String) : Bool
          if AccountRoleParam.role.matches?(name)
            AccountRoleParam.right.matches?(value) || AccountRoleParam.number.matches?(value)
          elsif AccountRoleParam.kind.matches?(name)
            AccountRoleParam.right.matches?(value) && value.compare("customer", case_insensitive: true) != 0
          elsif AccountRoleParam.permission.matches?(name)
            AccountRoleParam.grant.matches?(value)
          else
            AccountRoleParam.authority_code.matches?(name) && AccountRoleParam.authority.matches?(value)
          end
        end

        # `user.role`, `user[role]`, `roles[]`, and not `members[].role` or `messages[].role`.
        private def own?(path : String) : Bool
          path = path.rchop("[]")
          return false if path.includes?("[]")
          around = path.split(/[.\[\]"]+/).reject(&.empty?)
          around.pop?
          around.all? { |name| AccountRoleParam.own.matches?(Sent.bare(name)) }
        end

        # Which of the two it is, as the title says it.
        private def step(app : Context) : String?
          path = Sent.plain(Sent.path(app))
          page = Sent.page(app).try { |address| Sent.plain(address) }
          places = [path, app.host, page].compact
          return if places.any? { |place| AccountRoleParam.staff.matches?(place) }
          operation = Sent.operation(app.inputs).try { |found| Sent.plain(found.names) unless found.query? }
          return if page && for_others?(page)
          return "with its profile" if own_id?(app) || profile?(app, path, operation)
          return if places.any? { |place| ClientDecides.staff.matches?(place) || AccountRoleParam.console.matches?(place) } || inside?(app, page)
          "at sign-up" if {path, operation}.any? { |name| name && signs_up?(app, name) }
        end

        private def profile?(app : Context, path : String, operation : String?) : Bool
          return !AccountRoleParam.numbered.matches?(path) if AccountRoleParam.profile.matches?(path)
          return false if operation.nil? || !AccountRoleParam.profile_operation.matches?(operation)
          # Of whom, says an id.
          app.inputs.none? { |input| input.path.matches?(/\Avariables\.(?:\w{1,24}\.)?(?:user|profile|account|member)?_?id\z/i) }
        end

        # `/users/48213`, sent with a token that says it is 48213's.
        private def own_id?(app : Context) : Bool
          return false unless id = Sent.path(app)[/\/(?:users?|accounts?|members?|customers?|profiles?)\/([\w\-]{1,64})(?:\/profile)?\/?\z/i, 1]?
          token = app.req.headers.get?("Authorization").try(&.lstrip) || return false
          claims = JwtExpiredAccepted.claims(token.partition(' ')[2].strip) || return false
          {"sub", "id", "user_id", "userId", "uid"}.any? { |name| claims[name]?.try(&.to_s) == id }
        end

        private def signs_up?(app : Context, name : String) : Bool
          return false if app.req.method == "PATCH" || AccountRoleParam.other.matches?(name) || logged_in?(app)
          names = app.inputs.compact_map { |input| Sent.bare(input.name) unless input.value.empty? }
          return false unless names.any? { |field| AccountRoleParam.identity.matches?(field) } && names.none?(&.starts_with?(/meeting|room|lobby|game/))
          return true if AccountRoleParam.sign_up.matches?(name)
          return false unless names.any? { |field| AccountRoleParam.password.matches?(field) }
          AccountRoleParam.register.matches?(name) || (AccountRoleParam.collection.matches?(name) && !app.session_sent?)
        end

        # A client's own name and password (`Basic`), and a key of the application, are nobody's login. A JWT in
        # a cookie is one, unless it guards against forgery, is a sign-in on its way or numbers a visitor. Any JSON in
        # base64 opens on `eyJ`: Laravel's sealed cookies do, and so do those of analytics.
        private def logged_in?(app : Context) : Bool
          return true if app.req.headers.get_all("Cookie").any?(&.split(';').any? do |pair|
                           name, _, value = Utf8.subject(pair).partition('=')
                           value.lstrip.matches?(/\AeyJ[\w\-]+\.(?:eyJ|\.)/) && !name.matches?(/csrf|xsrf|state|nonce|pkce|verifier|callback|guest|anon|visitor|consent|cart|_vercel_jwt|cf_authorization/i)
                         end)
          CacheableApi::AUTH_HEADERS.any? do |name|
            CacheableApi.caller_header?(app, name) && !app.req.headers.get?(name).try(&.lstrip.downcase.starts_with?("basic "))
          end
        end

        # Is it a page of somebody who has signed in already?
        private def inside?(app : Context, page : String?) : Bool
          !page.nil? && app.session_sent? && !AccountRoleParam.entrance.matches?(page)
        end

        # Is it a page on which one person makes accounts for others?
        private def for_others?(page : String) : Bool
          AccountRoleParam.others.matches?(page) && {AccountRoleParam.sign_up, AccountRoleParam.register}.none?(&.matches?(page))
        end
      end
    end
  end
end
