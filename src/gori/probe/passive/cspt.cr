require "./rule"
require "./js_scan"
require "./post_message"

module Gori
  module Probe
    module Passive
      # Client-side path traversal suspicion (category "client"): a page/bundle script builds a
      # request URL from a URL-controlled value without encoding it — `fetch(`/api/u/${id}`)` with
      # `id` from the hash or a router param. A `../` in that value re-points the request at
      # another same-origin endpoint with the victim's cookies, and with a state-changing method
      # it is CSRF that SameSite and anti-CSRF tokens do not stop (Doyensec, CSPT2CSRF). Same
      # heuristic standing as `dom_xss`: one statement, no dataflow through variables.
      class Cspt < Rule
        def info : RuleInfo
          RuleInfo.new("cspt", "Client-side path traversal (suspected)",
            "Flags a URL-controlled value (location.hash, a router param, …) placed unencoded in the URL " \
            "argument of a request call (fetch, XMLHttpRequest, axios, jQuery.ajax, jQuery.load) in a page/bundle script.",
            Category::CLIENT)
        end

        # A message listener, read from the comment-stripped view (the event name is a string).
        # Only then does `e.data` count as postMessage data.
        # One pattern for each way to register one, with a prefilter where PCRE has nothing rare to skip
        # ahead on: as one alternation it cost four times as much. The third field says that the call names
        # its event, so a listener on some name of the script's own counts too.
        class_getter message_listeners : Array({Regex, Regex?, Bool}) do
          [{/addEventListener\s*(?:\?\.\s*)?\(\s*["'`](?:on)?message["'`]/, nil, true},
           {/attachEvent\s*(?:\?\.\s*)?\(\s*["'`](?:on)?message["'`]/, JsScan.old_event, true},
           {/\bmessageEvent\s*,/, JsScan.old_event, false},
           {/\bonmessage\s*=(?!=)/, JsScan.on_message, false},
           {/\bwindow\s*\)\s*\.\s*(?:on|bind)\s*\(\s*["'`](?:onmessage\s+)?message\b/, nil, false}].map { |(re, gate, named)| {Utf8.tolerant(re), gate, named} }
        end
        # A listener's object with one peer, by its name or by what it is made from.
        class_getter peer_name : Regex { /port|worker|socket|channel|source|stream|\A(?:ws|es|sse|p[12])\z/i }
        class_getter peer_made : Regex { Utf8.tolerant(/\bnew\s+[\w$.]*(?:Socket|Worker|Channel|EventSource)\b/) }
        MAX_LISTENERS = 64

        # Does `e.data` in script `i` come from a message to the window? A port, a socket and a worker
        # have one peer the script chose, and React's scheduler puts a port's listener in every bundle.
        def self.messages?(index : JsScan::SourceIndex, ctx : Context, i : Int32) : Bool
          return false unless index.any? { |(_, label)| label == JsScan::MESSAGE_DATA }
          kept = ctx.client_scripts_nocomment[i]
          bytes = kept.to_slice
          worker = nil
          read = 0
          message_listeners.each do |(re, gate, named)|
            next if !ctx.sieve.may?(re) || gate.try(&.matches?(kept)) == false
            kept.scan(re) do |m|
              return true if (read += 1) > MAX_LISTENERS
              receiver = JsScan.receiver_before(bytes, m.byte_begin(0))
              next if !JsScan.window?(receiver) && (!named || peer?(kept, receiver))
              return true unless PostMessage.own_scope?(receiver)
              worker = PostMessage.worker?(ctx.client_code[i], ctx) if worker.nil?
              return true unless worker
            end
          end
          false
        end

        # A window under a name of its own (`w` of `(function(w,d){…})(window,document)`) still counts.
        private def self.peer?(kept : String, receiver : String?) : Bool
          return true if receiver.nil? || receiver.empty? || peer_name.matches?(receiver)
          bytes = kept.to_slice
          kept.scan(peer_made) { |m| return true if JsScan.assigned_to?(bytes, m.byte_begin(0), receiver) }
          false
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          scripts = ctx.client_code
          return if scripts.empty? # before the Set: most flows carry no script
          seen = Set({String, String}).new
          budget = PostMessage::Budget.new
          scripts.each_with_index do |code, i|
            kept = ctx.client_scripts_nocomment[i]
            trusted = -> { PostMessage.trusted_spans(kept, code, budget, ctx.sieve) }
            JsScan.request_source_pairs(code, ctx.client_taint_index[i], true, kept, trusted, ctx.sieve).each do |(src, sink)|
              next unless seen.add?({src, sink})
              acc << Detection.new("cspt_suspected", Category::CLIENT, ctx.host, ctx.url,
                "Possible client-side path traversal (#{sink})", Store::Severity::Low,
                "#{src} → #{sink}", ctx.fid)
            end
          end
        end
      end
    end
  end
end
