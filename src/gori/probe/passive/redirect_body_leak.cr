require "uri"
require "./rule"
require "../../media_type"
require "../../sign_in"

module Gori
  module Probe
    module Passive
      # A redirect that still carries the page it was meant to withhold (category "infoleak"). PHP's
      # `header("Location: /login")` without `exit`, a filter that forgets to return, a handler that
      # redirects after it rendered: the browser leaves for the sign-in page and nobody sees that the
      # body held the admin page, but a proxy does. It is an access control bypass by itself, and the
      # code behind it usually ran too.
      #
      # Every framework writes a body for its redirects ("Found. Redirecting to …", a styled page with
      # one link), so size alone says nothing. What counts is content no such notice has: an HTML page
      # with text of its own and a form, a table or several links, or a JSON object with many members.
      # Of 498 redirects of 85 public sites, 9 in 10 had a body under 300 bytes, and the one longer
      # than 4 KiB was a Next.js shell with no text in it.
      #
      # Medium when the redirect goes to a sign-in or denial page, which says the server meant to
      # refuse. Low for any other, where the page may be one anyone can open.
      #
      # A body that is itself a sign-in page is left alone: the server sent the page it points to. A
      # password field in a page of many rows or links, or a second one, does not make one: the page that
      # lists the users also adds them, and a profile changes its password. JSON counts only when the
      # server meant to refuse: a 303 with the state of a job is ordinary REST.
      class RedirectBodyLeak < Rule
        def info : RuleInfo
          RuleInfo.new("redirect_body_leak", "Page content in a redirect",
            "Flags a redirect whose body still carries a full page or JSON record (execution after redirect), above all one to a sign-in page.",
            Category::INFOLEAK)
        end

        REDIRECTS = {301, 302, 303, 307, 308}

        # Under this a body is a notice.
        MIN_BODY = 512
        # Letters and digits of the text a visitor would read, links to addresses left out.
        MIN_TEXT  = 160
        MIN_LINKS =   4
        # The names of one record, or of a few in a list of them.
        MIN_NAMES   =  8
        MIN_MEMBERS = 24

        class_getter hidden : Regex { Utf8.tolerant(/<(script|style|title|noscript|template|svg)\b[^<>]*+>(?:[^<]++|<(?!\/\1\b))*+(?:<\/\1\s*+>|\z)|<!--(?:[^\-]++|-(?!->))*+(?:-->|\z)/i) }
        class_getter tag : Regex { Utf8.tolerant(/<[^<>]*+>/) }
        class_getter word : Regex { Utf8.tolerant(/\S++/) }
        class_getter link : Regex { Utf8.tolerant(/<a\b[^>]{0,400}?\shref\s*=\s*["']?([^"'\s>]{1,300})/i) }
        class_getter form : Regex { Utf8.tolerant(/<(form|table|select|textarea)\b/i) }
        # A form laid out in a table has a few of these.
        MIN_ROWS = 6
        class_getter data_row : Regex { Utf8.tolerant(/<t(?:h|r)\b/i) }
        # More than a sign-in page links to, with its providers, its terms and its help.
        PAGE_LINKS = 10
        # `Last login: …` and `Login history` head the page of a user who is in.
        class_getter sign_in_title : Regex do
          own = %q(\b(?<!last |recent |failed )(?:log|sign)[\s\-]?(?:in|on)\b(?!\s*+(?:history|attempts?|activity|logs?|records?|sessions?|settings|methods?|options)\b))
          latin = %q((?<!lịch sử |nhật ký |quản lý |laatst )\b(?:anmelden|iniciar sesión|accedi|inloggen|zaloguj|войти|đăng nhập|logga in)\b(?!\s*+(?:geschiedenis|histori[ek])))
          # Also what comes in (`Data Barang Masuk`), an entry or a connection of any kind, so it has to be the whole name.
          alone = %q((?<=[>|\-–—:·»]|[>|\-–—:·»]\s|page de |silakan |halaman )(?:masuk(?:\s++(?:ke|untuk)\b[^<]*+)?|giriş(?:\s++yap\w*+)?|entrar(?:\s++(?:no sistema|na [^<]{0,20}conta))?|connexion(?:\s++(?:à|au|a)\b[^<]*+)?|anmeldung|вход(?:\s++(?:в|для|на)\b[^<]*+)?)(?=\s*+(?:[<|\-–—:·«]|\z)))
          cjk = %q((?<!최근 |마지막 )로그인(?!\s*+(?:기록|이력|내역|로그|현황|횟수|시도|실패))|ログイン(?!\s*+(?:履歴|記録))|登[录錄入](?!\s*+(?:日志|日誌|记录|記錄|历史|歷史)))
          Utf8.tolerant(/<(?:title|h1|(h2))\b[^<>]{0,200}>[^<]{0,100}?(?:#{own}|#{latin}|#{alone}|#{cjk})/i)
        end
        # `index.php?page=login`: the page is a parameter of a front controller.
        class_getter sign_in_query : Regex { /[?&](?:page|action|view|route|path|r|p|do|op|mod|module|controller)=[^&#]{0,100}(?:log|sign)[\-_]?(?:in|on)\b/i }

        # An error in JSON has as many members as a record: a timestamp, a path, a trace id.
        class_getter json_error : Regex { Utf8.tolerant(/\A\s*+\{[^{}\[\]]*?"(?:error|errors|exception)"\s*:/) }
        class_getter json_key : Regex { Utf8.tolerant(/"([^"\\]{1,64})"\s*:/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && REDIRECTS.includes?(resp.status)
          return unless (body = ctx.detail.response_body) && body.size >= MIN_BODY / 8
          return unless location = resp.headers.get?("Location").try(&.strip).presence
          return unless (text = ctx.body_text) && text.bytesize >= MIN_BODY
          path = path_of(location)
          refused = SignIn.page?(path) || RedirectBodyLeak.sign_in_query.matches?(Utf8.subject(location))
          return unless content = content_of(ctx, text, location, path, refused)
          title = refused ? "Redirect to a sign-in page still carries content" : "Redirect still carries a full page"
          acc << Detection.new("redirect_body_leak", Category::INFOLEAK, ctx.host, ctx.url, title,
            refused ? Store::Severity::Medium : Store::Severity::Low,
            "#{resp.status} to #{evidence_text(path)} with #{content}", ctx.fid)
        end

        private def content_of(ctx : Context, text : String, location : String, path : String, refused : Bool) : String?
          return page_content(text, location, path, refused) if ctx.html?
          return unless refused && Gori::MediaType.json_document?(ctx.content_type) && !RedirectBodyLeak.json_error.matches?(text)
          names = Set(String).new
          members = 0
          text.scan(RedirectBodyLeak.json_key) do |m|
            names << m[1]
            return "a JSON record" if names.size >= MIN_NAMES || (members += 1) >= MIN_MEMBERS
          end
          nil
        end

        private def sign_in_page?(text : String) : Bool
          boxed = false
          text.scan(RedirectBodyLeak.sign_in_title) { |m| m[1]? ? (boxed = true) : return true }
          one_password = SignIn.password_field.matches?(text) && !several_passwords?(text)
          # A box to sign in with, which a page of data may have as well.
          return false if !(boxed || one_password) || data_table?(text)
          (boxed && one_password) || !many_links?(text)
        end

        private def several_passwords?(text : String) : Bool
          fields = 0
          text.scan(SignIn.password_field) { return true if (fields += 1) > 1 }
          false
        end

        private def many_links?(text : String) : Bool
          links = Set(String).new
          text.scan(RedirectBodyLeak.link) { |m| links << m[1]; return true if links.size >= PAGE_LINKS }
          false
        end

        # The form of the sign-in page the redirect leads to. Any page of a front controller posts to
        # `index.php`.
        private def posts_to?(text : String, path : String) : Bool
          path.size > 1 && (text.includes?("action=\"#{path}\"") || text.includes?("action='#{path}'"))
        end

        private def data_table?(text : String) : Bool
          rows = 0
          text.scan(RedirectBodyLeak.data_row) { return true if (rows += 1) >= MIN_ROWS }
          false
        end

        private def page_content(text : String, location : String, path : String, refused : Bool) : String?
          return if sign_in_page?(text) || (refused && posts_to?(text, path))
          visible = text.gsub(RedirectBodyLeak.hidden, " ")
          parts = parts_of(visible, location)
          return if parts.empty?
          letters = 0
          visible.gsub(RedirectBodyLeak.tag, " ").scan(RedirectBodyLeak.word) do |m|
            # An address, which a notice prints in full. Japanese and Thai write a sentence as one word.
            next if m[0].size > 40 && m[0].ascii_only?
            letters += m[0].count(&.alphanumeric?)
            break if letters >= MIN_TEXT
          end
          "a page (#{parts.join(" and ")})" if letters >= MIN_TEXT
        end

        # What the page has that a notice does not.
        private def parts_of(page : String, location : String) : Array(String)
          parts = [] of String
          names = Set(String).new
          page.scan(RedirectBodyLeak.form) { |m| names << m[1].downcase; break if names.size > 4 }
          parts << "form" if names.includes?("form") || names.includes?("textarea") || names.includes?("select")
          parts << "table" if names.includes?("table")
          links = Set(String).new
          page.scan(RedirectBodyLeak.link) do |m|
            links << m[1] unless m[1] == location || m[1].starts_with?('#')
            break if links.size >= MIN_LINKS
          end
          parts << "links" if links.size >= MIN_LINKS
          parts
        end

        private def path_of(location : String) : String
          value = Utf8.subject(location).partition('?')[0].partition('#')[0]
          if (scheme = value.index("://")) || value.starts_with?("//")
            from = scheme ? scheme + 3 : 2
            value = (slash = value.index('/', from)) ? value[slash..] : "/"
          end
          value.presence || "/"
        end
      end
    end
  end
end
