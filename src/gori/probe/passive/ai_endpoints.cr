require "json"
require "./rule"
require "./json_objects"
require "../../json_rpc"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # Two leads on the AI endpoints of an application (category "infoleak"), each read from one flow:
      #
      #   * `llm_client_prompt` (Low): the browser sends the system prompt. The application's own rules
      #     for the model then live in a request the user edits, so they can be read, replaced or
      #     dropped, and the endpoint is a free general-purpose model. Requests to a model vendor's own
      #     API are left out: there the page works with the user's key, on the user's account.
      #   * `mcp_open_tools`: a Model Context Protocol server lists its tools to a caller with no
      #     credential. The protocol asks for `Authorization` on every request, so a session id does not
      #     count as one. Many documentation servers are open on purpose, so it is Low, and Medium when a
      #     tool by its name or its own annotation changes something or runs code.
      class AiEndpoints < Rule
        def info : RuleInfo
          RuleInfo.new("ai_endpoints", "LLM and MCP endpoint exposure",
            "Flags a browser request that carries the LLM system prompt, and an MCP server that lists its tools without credentials.",
            Category::INFOLEAK)
        end

        VENDOR_HOSTS = {"openai.com", "chatgpt.com", "anthropic.com", "claude.ai", "googleapis.com", "openrouter.ai", "groq.com", "mistral.ai",
                        "deepseek.com", "x.ai", "cohere.com", "cohere.ai", "perplexity.ai", "together.xyz", "together.ai",
                        "fireworks.ai", "huggingface.co", "openai.azure.com", "cognitiveservices.azure.com", "services.ai.azure.com",
                        "cerebras.ai", "moonshot.ai", "moonshot.cn", "dashscope.aliyuncs.com", "dashscope-intl.aliyuncs.com", "siliconflow.cn",
                        "siliconflow.com", "z.ai", "bigmodel.cn", "integrate.api.nvidia.com", "sambanova.ai", "deepinfra.com", "novita.ai",
                        "hyperbolic.xyz", "minimax.io", "api.poe.com", "replicate.com", "githubcopilot.com", "ai-gateway.vercel.sh",
                        "gateway.ai.cloudflare.com"}
        # A model server on the operator's own machine.
        LOCAL_HOSTS = {"localhost", "127.0.0.1", "::1", "[::1]"}

        # A message whose author is the system, in either order of its members. The text is what makes it a
        # message: an invitation has `"role":"developer"` too.
        class_getter system_role : Regex do
          Utf8.tolerant(/"role"\s*:\s*"(?:system|developer)"\s*,[^{}]{0,200}?"(?:content|parts|text)"\s*:|"(?:content|text)"\s*:\s*(?:"(?:[^"\\]|\\.)*+"|\[[^\[\]]{0,2000}\])\s*,(?:[^{}]{0,200}?,)?\s*"role"\s*:\s*"(?:system|developer)"|\}\s*\]\s*,(?:[^{}\[\]]{0,200}?,)?\s*"role"\s*:\s*"(?:system|developer)"/)
        end
        class_getter messages : Regex { Utf8.tolerant(/"(?:input|contents|\w{0,40}?(?:[Mm]essages|[Hh]istory|[Cc]onversation))"\s*:\s*\[\s*\{/) }
        # What the user says, in an endpoint that takes one message at a time. A `systemPrompt` without it
        # is the settings of an assistant its owner saves, or a notice to everyone.
        USER_TURN = Set{"message", "prompt", "query", "question", "input", "text", "content", "usermessage", "userprompt", "userinput"}
        # A prompt has more than a word in it. `system` is Anthropic's name for it and `instructions` the
        # Responses API's, and both are also anybody's.
        class_getter prompt_member : Regex { Utf8.tolerant(/"((?i:system_?prompt|system_?message|system_?instructions?)|system|instructions)"\s*:\s*(?:"(?=[^"\\]{0,80}[\s\x{80}-\x{10FFFF}])[^"]{20}|\{\s*"parts"\s*:|\[\s*\{\s*"(?:type|text)"\s*:)/) }

        TOOLS_LIST = %("tools/list")
        # What a name says about a tool that does more than read, one word of it at a time.
        ACTING = Set{"exec", "execute", "run", "shell", "bash", "command", "cmd", "eval", "sql", "write", "delete", "remove", "drop",
                     "update", "create", "insert", "upsert", "send", "post", "put", "patch", "upload", "deploy", "kill", "restart",
                     "transfer", "pay", "refund", "approve", "grant", "revoke", "reset", "edit", "modify", "set", "add", "publish",
                     "invite", "merge", "cancel", "purchase", "order", "terminate", "enable", "disable", "assign", "rename", "restore",
                     "install", "trigger"}
        # Verbs only where a name opens on one: `close_issue`, not `browse_book`.
        OPENING = Set{"change", "close", "reply", "comment", "move", "archive", "start", "stop", "schedule", "book", "register",
                      "submit", "push", "import"}

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status)
          check_prompt(ctx, acc)
          check_tools(ctx, acc)
        end

        private def check_prompt(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.req.method == "POST" && ctx.sent_by_page? && (body = ctx.request_body_text)
          return if vendor?(ctx.host.downcase)
          evidence = prompt_in(body)
          return unless evidence
          acc << Detection.new("llm_client_prompt", Category::INFOLEAK, ctx.host, ctx.url,
            "LLM system prompt is supplied by the browser", Store::Severity::Low, evidence, ctx.fid)
        end

        # Not `includes?`, which takes ten times as long over the body of an upload.
        class_getter role : Regex { Utf8.tolerant(/"role"/) }
        class_getter tools_list : Regex { Utf8.tolerant(/#{TOOLS_LIST}/) }

        private def prompt_in(body : String) : String?
          chat = AiEndpoints.role.matches?(body) && AiEndpoints.messages.matches?(body)
          return "a system message in the request" if chat && AiEndpoints.system_role.matches?(body)
          return unless m = AiEndpoints.prompt_member.match(body)
          talks = case m[1]
                  when "system"       then chat
                  when "instructions" then body.includes?(%("model")) && body.includes?(%("input"))
                  else                     chat || user_turn?(body, m[1])
                  end
          "\"#{m[1]}\" in the request" if talks
        end

        # What the user says stands beside the prompt or at the top. Deeper down it is the greeting of an
        # assistant being saved, or a step of a workflow.
        private def user_turn?(body : String, prompt : String) : Bool
          said = false
          JsonObjects.each(body) do |members|
            said = members.any? { |m| !m.number? && USER_TURN.includes?(m.key.downcase.delete('_')) }
            !(said && members.any? { |m| m.key == prompt })
          end
          said
        end

        private def vendor?(host : String) : Bool
          LOCAL_HOSTS.includes?(host) || VENDOR_HOSTS.any? { |d| host == d || host.ends_with?(".#{d}") }
        end

        private def check_tools(ctx : Context, acc : Array(Detection)) : Nil
          body = ctx.request_body_text
          return unless body && AiEndpoints.tools_list.matches?(body)
          return if LOCAL_HOSTS.includes?(ctx.host.downcase) || !ctx.anonymous? || keyed?(ctx)
          tools = listed(ctx)
          names = tools.compact_map(&.["name"]?.try(&.as_s?))
          return if names.empty?
          acting = tools.compact_map { |tool| acting_name(tool) }
          shown = (acting.empty? ? names : acting).first(4).map { |n| evidence_text(n, 40) }.join(' ')
          acc << Detection.new("mcp_open_tools", Category::INFOLEAK, ctx.host, ctx.url,
            "MCP server lists its tools without credentials", acting.empty? ? Store::Severity::Low : Store::Severity::Medium,
            "#{names.size} #{names.size == 1 ? "tool" : "tools"}: #{shown}", ctx.fid)
        end

        private def listed(ctx : Context) : Array(Hash(String, JSON::Any))
          detail = ctx.detail
          exchange = JsonRpc.from_flow(detail.request_head, detail.request_body, detail.response_head, detail.response_body)
          reply = exchange.try(&.calls.find { |c| c.method == "tools/list" && !c.error }).try(&.reply)
          tools = reply && JSON.parse(reply).as_h?.try(&.["tools"]?).try(&.as_a?)
          tools ? tools.compact_map(&.as_h?) : [] of Hash(String, JSON::Any)
        rescue JSON::ParseException
          [] of Hash(String, JSON::Any)
        end

        # A key in the URL is a credential too, the usual one of a hosted MCP server: a parameter, or a
        # path segment nobody can guess. Google's key names no user, but it does open the server.
        class_getter key_param : Regex { /key|token|auth|secret|sig|\Acode\z/i }
        class_getter key_segment : Regex { /\/(?=[^\/]*\d)(?=[^\/]*[A-Za-z])[A-Za-z0-9_\-]{24,}(?:\/|\z)/ }

        private def keyed?(ctx : Context) : Bool
          return true if ctx.req.headers.get?("X-Goog-Api-Key").try(&.presence)
          return true if AiEndpoints.key_segment.matches?(Utf8.subject(ctx.req.target.partition('?')[0]))
          ctx.query_pairs.any? { |(name, value)| !value.empty? && AiEndpoints.key_param.matches?(name) }
        end

        # The tool's name when it does more than read. The server's own `readOnlyHint` and
        # `destructiveHint` go first, then a word that only reads: `get_order_status` and
        # `blog_post_search` change nothing, `fetch_and_run` does.
        READING = Set{"get", "list", "search", "read", "find", "fetch", "lookup", "describe", "show", "view", "count", "check",
                      "query", "status", "history", "details", "info"}
        # In front of a name these are as often its noun: `order_status`, `post_search`.
        NOUNS = Set{"order", "post", "command", "sql"}
        # What such a word stands in front of as a noun: `start_time`, `close_price`, `change_log`.
        class_getter readout : Regex { /\A(?:(?:start|stop|close)_(?:end_)?(?:times?|dates?|prices?|logs?|hours|rates?)|change_logs?|book_availability)\z/ }
        # Verbs no word beside them softens.
        STRONG = Set{"exec", "execute", "run", "shell", "bash", "cmd", "eval", "write", "delete", "remove", "drop", "deploy", "kill",
                     "terminate", "transfer", "pay", "refund", "purchase"}

        private def acting_name(members : Hash(String, JSON::Any)) : String?
          name = members["name"]?.try(&.as_s?) || return
          hints = members["annotations"]?.try(&.as_h?)
          return if hints.try(&.["readOnlyHint"]?) == true
          return name if hints.try(&.["destructiveHint"]?) == true
          words = name.gsub(/([a-z\d])([A-Z])/, "\\1 \\2").downcase.split(/[^a-z\d]+/)
          name if acts?(words)
        end

        private def acts?(words : Array(String)) : Bool
          if READING.includes?(words[0]?)
            # `get_workflow_run` reads one.
            and = words.index("and") || return false
            return words.skip(and).any? { |w| ACTING.includes?(w) }
          end
          # `update_user_info` updates.
          return true if ACTING.includes?(words[0]?) && !NOUNS.includes?(words[0]?)
          return true if words.size > 1 && OPENING.includes?(words[0]) && words.none? { |w| READING.includes?(w) } && !AiEndpoints.readout.matches?(words.join('_'))
          words.any? { |w| STRONG.includes?(w) } || (words.any? { |w| ACTING.includes?(w) } && words.none? { |w| READING.includes?(w) })
        end
      end
    end
  end
end
