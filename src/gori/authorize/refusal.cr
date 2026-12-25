require "json"
require "../sign_in"
require "../utf8"

module Gori
  module Authorize
    # What a 2xx body says about itself: that it is a refusal, a sign-in form, or an app shell with
    # nothing of its own in it. Each test errs towards "no": a missed one leaves a verdict as the
    # status and the bytes alone would have it.
    module Refusal
      # A refusal is a short envelope. Past this a body is read as content.
      ENVELOPE_MAX = 4096

      CODE_KEYS = {"code", "status", "statusCode", "status_code", "errorCode", "error_code", "error", "extensions", "meta"}
      # A record can hold a `code` or a `status` of its own (a room 403, a payment that is
      # `unauthorized`), so a code counts only beside one of these.
      SPEAKING_KEYS = {"message", "msg", "error", "errors", "detail", "reason", "error_description", "success", "ok"}
      DATA_KEYS     = {"data", "result", "results", "items", "payload", "content"}
      WORDS         = Set{"UNAUTHENTICATED", "UNAUTHORIZED", "UNAUTHORISED", "FORBIDDEN", "ACCESS_DENIED",
                          "PERMISSION_DENIED", "NOT_AUTHENTICATED", "NOT_AUTHORIZED", "AUTHENTICATION_REQUIRED",
                          "LOGIN_REQUIRED", "INVALID_TOKEN", "TOKEN_EXPIRED"}

      # The code a JSON envelope refuses with (`{"code":401,"msg":"…"}`, a GraphQL `UNAUTHENTICATED`
      # with no data), or nil.
      def self.stated_code(doc : Hash(String, JSON::Any)) : String?
        return nil unless SPEAKING_KEYS.any? { |k| doc.has_key?(k) }
        return nil if {"success", "ok"}.any? { |k| doc[k]?.try(&.raw) == true }
        return nil if DATA_KEYS.any? { |k| doc[k]?.try { |v| !blank?(v) } }
        code_in(doc) || doc["errors"]?.try(&.as_a?).try(&.first?).try(&.as_h?).try { |e| code_in(e) }
      end

      private def self.code_in(doc : Hash(String, JSON::Any), deep : Bool = true) : String?
        CODE_KEYS.each do |key|
          value = doc[key]? || next
          if nested = value.as_h?
            found = deep ? code_in(nested, false) : nil
            return found if found
          elsif found = refusing(key, value)
            return found
          end
        end
        nil
      end

      private def self.refusing(key : String, value : JSON::Any) : String?
        text = value.as_i64?.try(&.to_s) || value.as_s? || return nil
        return text if text == "401" || text == "403"
        return nil if key == "status" # a record's own state as often as a refusal
        word = text.upcase.tr("- ", "__")
        word if WORDS.includes?(word)
      end

      # Nothing in it: null, empty, or an object whose every value is (`{"me":null}`).
      private def self.blank?(value : JSON::Any) : Bool
        case raw = value.raw
        when Nil, false then true
        when String     then raw.empty?
        when Array      then raw.empty?
        when Hash       then raw.each_value.all? { |v| blank?(v) }
        else                 false
        end
      end

      # Sentences that turn a requester away, wherever their lines break. Whole phrases only: a page
      # about permissions, or one with a "Sign in" link, has the words.
      #
      # A pattern each, and each opens with a literal, because a page of text goes through all of
      # them: as one alternation they cost eight times as much.
      GRANT   = "(?:\\w+ ){0,3}(?:permissions?|access|privileges?|rights|authori[sz]ation)\\b"
      DENIALS = [
        "access (?:(?:is|was|has been) )?(?:denied|forbidden|restricted)\\b",
        "permission (?:(?:is|was) )?(?:denied|required)\\b",
        "not (?:authori[sz]ed|permitted|allowed) to\\b",
        "not (?:authori[sz]ed|allowed)[.!]?\\s*$",
        "not (?:logged in|signed in|authenticated)\\b",
        "unauthori[sz]ed access\\b",
        "^[^\\S\\n]*(?:40[13] )?(?:unauthori[sz]ed|forbidden)\\s*(?:$|[.!:(|-])",
        "do(?:es)? not have #{GRANT}",
        "n['’]t have #{GRANT}",
        "insufficient (?:permissions?|privileges?|scopes?|access rights)\\b",
        "\\bno (?:permissions?|privileges?|access rights)\\b",
        "missing (?:permissions?|privileges?|scopes?)\\b",
        "log ?in (?:is )?required\\b",
        "sign[ -]?in (?:is )?required\\b",
        "authentication (?:is )?required\\b",
        "authori[sz]ation (?:is )?required\\b",
        "must (?:first )?(?:be (?:logged|signed) in|log ?in|sign ?in|authenticate)\\b",
        "need to (?:first )?(?:be (?:logged|signed) in|log ?in|sign ?in|authenticate)\\b",
        "please (?:first )?(?:log ?in|sign ?in|authenticate)\\b",
        "session (?:(?:has|is|was) )?(?:expired|timed out|invalid)\\b",
        "session has ended\\b",
        "token (?:(?:has|is|was) )?(?:missing|expired|invalid|required)\\b",
        "invalid (?:(?:access|auth|id|bearer) )?(?:token|session|credentials)\\b",
        "expired (?:(?:access|auth|id|bearer) )?(?:token|session)\\b",
        "acceso denegado", "no tienes? permisos?\\b", "zugriff verweigert", "keine berechtigung", "acesso negado",
      ].map { |phrase| denial(phrase) }

      # The same for a text with a letter outside ASCII.
      DENIALS_ELSEWHERE = [
        "권한이? ?(?:없|부족)",
        "접근[이을]? ?(?:거부|제한|차단|할 수 없)",
        "로그인이? ?(?:필요|후|해 ?주|하셔야|하세요)",
        "세션이? ?(?:만료|종료|끊)",
        "인증이? ?(?:필요|실패|되지|만료)",
        "権限が(?:ありません|ない|不足)",
        "アクセス[がは]?(?:拒否|できません|禁止)",
        "ログイン(?:が必要|してください)",
        "セッション[がの]?(?:切れ|期限|タイムアウト|無効)",
        "[没沒]有(?:访问|存取)?[权權]限",
        "[无無](?:访问|存取)?(?:[权權]限|权访问)",
        "[权權]限不足",
        "[请請](?:先|重新)?登[录陆入錄]",
        "未登[录入錄]",
        "(?:登录|登入|会话)已?(?:过期|失效|逾時)",
        "拒[绝絕](?:访问|存取)",
        "accès (?:refusé|interdit)", "sem permissão",
      ].map { |phrase| denial(phrase) }

      private def self.denial(phrase : String) : Regex
        Utf8.tolerant(Regex.new(phrase.gsub(' ', "\\s+").gsub("\\s+?", "\\s*"),
          Regex::Options::IGNORE_CASE | Regex::Options::MULTILINE_ONLY))
      end

      def self.denies?(text : String) : Bool
        DENIALS.any?(&.matches?(text)) ||
          (!text.ascii_only? && DENIALS_ELSEWHERE.any?(&.matches?(text)))
      end

      # What a page says to somebody who is reading it: that commenting on it, editing it or seeing the
      # rest takes more.
      PROMPTS = [
        /(?:log ?in|sign ?in|(?:logged|signed) in|permissions?|allowed|authori[sz]ed|permitted)\s+to\s+(?:edit|modify|update|change|delete|comment|reply|post|vote|rate|like|follow|bookmark|save|(?:see|view|read)\s+(?:all|more|the\s+(?:rest|full)))\b/i,
        /(?:댓글|답글|글쓰기|좋아요|추천|수정|삭제|더 ?보)[^.\n]{0,20}(?:로그인|권한)[^.\n]{0,8}/,
        /로그인[^.\n]{0,8}(?:댓글|답글|글쓰기|좋아요|추천|더 ?보)/,
      ].map { |rx| Utf8.tolerant(rx) }

      # A page with no more to say than this is the denial itself, whatever it takes to edit.
      PROMPT_MIN = 512

      # `denies?` for an answer to a request that only reads.
      def self.turns_away?(text : String) : Bool
        denies?(text) && (text.bytesize < PROMPT_MIN || denies?(PROMPTS.reduce(text) { |left, prompt| left.gsub(prompt, " ... ") }))
      end

      # Sentences for a thing that was done. Not "locked" or "revoked" on their own, nor the Korean for
      # "approved users only": those are why somebody is turned away.
      CARRIED_OUT = [
        /\b(?:changed|updated|reset|sent|posted|saved|registered|created|deleted|removed|added|submitted|completed?|success\w*|verified|confirmed|approved|(?:de)?activated|enabled|unlocked|cancell?ed|(?:logged|signed) out|sessions? (?:(?:was|were|has been|have been) )?revoked)\b/i,
        /(?:변경|저장|등록|발송|전송|삭제|수정|처리|신청|가입|초기화|재설정|승인|취소|해지|탈퇴|적용|반영|발급|해제|추가|접수|예약|로그아웃|업데이트)(?:이|을|를)? ?(?:되었|됐|했|하였)|(?:변경|초기화|재설정)된|(?:완료|성공)(?!(?:하|되)지)/,
        /(?:変更|送信|保存|更新|登録|削除|リセット|設定|ログアウト)(?:し|され)|完了|成功|已(?:修改|重置|更新|更改|删除|保存|提交|注销)/,
      ].map { |rx| Utf8.tolerant(rx) }
      # "Your changes were not saved", "Your email must be verified".
      UNDONE = Utf8.tolerant(/(?:\b(?:not|never|nothing|must|should)|n['’]t)(?: (?:be|been|was|were|is|are|first)){0,2} \w+/i)

      # Does it say that something was done? Signing in again is what comes after a new password.
      def self.carried_out?(text : String) : Bool
        done = text.gsub(UNDONE, " ")
        CARRIED_OUT.any?(&.matches?(done))
      end

      # Only the first of a page is searched: a sign-in form is near the top of a short one.
      FORM_WINDOW = 256 * 1024

      # Does this page ask for one password? A sign-up or change-password form asks for more.
      def self.sign_in_form?(body : Bytes?) : Bool
        return false if body.nil? || !markup?(body)
        text = Utf8.text(body[0, {body.size, FORM_WINDOW}.min])
        first = SignIn.password_field.match(text) || return false
        SignIn.password_field.match(text, first.end).nil?
      end

      SHELL_MAX        = 64 * 1024
      SHELL_TEXT_MAX   =   40 # "Loading…"
      SHELL_INLINE_MAX = 4096
      SHELL_TAG_MAX    = 1024
      # Elements whose content is not text the page shows.
      UNSEEN = {"script", "style", "noscript", "title", "template"}

      # Tags that show or hold something without any text: a form filled in, a picture, a link.
      CONTENT_TAG = /\A<(?:a|area|audio|button|embed|iframe|img|input|object|option|select|textarea|video)\b/
      # Nuxt's payload is no JSON: `data:[{order:{id:1}}]`. In lowercase, as the page is read here.
      NUXT_DATA = Utf8.tolerant(/\b(?:data|state|fetch):\s*[\[{]\s*[^\]}\s]/)
      # A value of some length handed to the script by an attribute.
      DATA_ATTRIBUTE = /\sdata-[^\s=>]+\s*=\s*["']?[^"'\s>]{8}/

      # Is this page only a frame a script fills in: no text of its own, no data inlined, and an
      # external script? A single-page app answers every route with it, whoever asks, so two equal
      # copies say nothing about the data behind the route.
      def self.app_shell?(body : Bytes?) : Bool
        return false if body.nil? || body.size > SHELL_MAX || !markup?(body)
        ShellScan.new(lowered(body)).shell?
      end

      # A scanner rather than patterns, so an unclosed tag costs one pass and not one per tag.
      private class ShellScan
        def initialize(@page : String)
          @at = @text = @inline = 0
          @loads = false
        end

        def shell? : Bool
          while open = text_until_tag
            return false if @text > SHELL_TEXT_MAX || !pass(open)
          end
          @loads && @text <= SHELL_TEXT_MAX
        end

        # Counts the text up to the next `<` and answers where that is.
        private def text_until_tag : Int32?
          open = @page.byte_index('<'.ord, @at)
          @text += @page.to_slice[@at...(open || @page.bytesize)].count { |b| !b.unsafe_chr.ascii_whitespace? }
          open
        end

        # Moves past the comment, or the tag and any content the page does not show. False for one
        # that never closes and for one that carries data.
        private def pass(open : Int32) : Bool
          if @page.byte_slice(open, 4) == "<!--"
            @at = (@page.byte_index("-->", open) || return false) + 3
            return true
          end
          close = @page.byte_index('>'.ord, open) || return false
          tag = @page.byte_slice(open, close - open)
          return false if tag.bytesize > SHELL_TAG_MAX || data?(tag)
          @at = close + 1
          name = UNSEEN.find { |n| tag.byte_slice(1, n.bytesize) == n }
          return !carries_content?(tag) unless name
          stop = @page.byte_index("</#{name}", @at) || return false
          return false if name == "script" && !script(tag, @page.byte_slice(@at, stop - @at))
          @at = stop
          true
        end

        private def script(tag : String, code : String) : Bool
          @loads ||= tag.includes?("src=")
          @inline += code.bytesize
          @inline <= SHELL_INLINE_MAX && !data?(code) && !(code.includes?("__nuxt__") && code.matches?(NUXT_DATA))
        end

        private def carries_content?(tag : String) : Bool
          text = tag.scrub
          text.matches?(CONTENT_TAG) || text.matches?(DATA_ATTRIBUTE)
        end

        # Inlined JSON, as is (`{"user":…}`) or escaped into an attribute.
        private def data?(text : String) : Bool
          text.includes?("\":") || text.includes?("&quot;") || text.includes?("&#34;")
        end
      end

      # ASCII letters lowered and nothing else, so tag names compare and offsets hold.
      private def self.lowered(body : Bytes) : String
        String.new(body.map { |b| b.unsafe_chr.ascii_uppercase? ? b | 0x20_u8 : b })
      end

      private def self.markup?(body : Bytes) : Bool
        body.find { |b| !b.unsafe_chr.ascii_whitespace? && b < 0x80_u8 } == 0x3c_u8 # <, past a BOM
      end
    end
  end
end
