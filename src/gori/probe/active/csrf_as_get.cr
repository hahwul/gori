require "./csrf_unprotected"

module Gori
  module Probe
    module Active
      # A POST that works as a GET as well, with its fields in the query: a route for every method, a handler that
      # reads its parameters wherever they are. That undoes the protection of `SameSite=Lax`, since a browser
      # sends such cookies along with a link that is followed, and that of a token, which most frameworks check
      # on a POST alone. So it is asked about a request with a token as well, and the token stays out.
      #
      #   1. the GET with the fields, as a link on another site: answered as the capture was;
      #   2. the GET without them: answered in another way. A page or a redirect that every GET of this path gets
      #      says nothing about the fields;
      #   3. the first without the session: answered in another way, as in `CsrfTokenUnchecked`.
      #
      # It repeats the captured action, and runs only where unsafe methods are allowed. Requests that read are left
      # out, and the severity is `CsrfUnprotected`'s. Not for a body with a file or with JSON inside JSON, nor for
      # one with a password or a card number, which the address would leave in the server's log.
      class CsrfAsGet < CsrfUnprotected
        # By the digits of the value as well: `cc` is a line of a mail, `card_id` one of a board, `pin` a switch.
        CARD = Utf8.tolerant(/(?<![a-z])(?:cc|card|iban)(?![a-z])/i)
        CODE = Utf8.tolerant(/(?<![a-z])(?:cvv2?|cvc|ssn|otp|pin|passcode)(?![a-z])/i)

        # Longer than this, a server may refuse the address for its length.
        MAX_QUERY = 6000

        def info : RuleInfo
          RuleInfo.new("csrf_as_get", "POST accepted as GET (CSRF)",
            "Sends a cookie-authenticated POST again as a link with its fields in the query and without its anti-CSRF token; " \
            "flags a server that answers as before. Repeats the captured action.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..3
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          surface, tokens = gate(detail, opts) || return nil
          fields = fields(detail, surface, tokens) || return nil
          link = as_link(detail, tokens, fields)
          return nil if tokens.in?(link)
          nobody = rebuild(link, nil) do |lines|
            lines.map! { |line| header_name(line) == "cookie" ? CrossSite.without_session(line) : line }.reject!(&.empty?)
          end
          Plan.new(link, [Param.new("token", tokens.names, "")], key_string(detail, surface), [as_link(detail, tokens, ""), nobody])
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          false
        end

        # Each control only where the ones before it leave the question open.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          !holds?(results, detail)
        end

        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          plan.followups[index]
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless results.size == 3 && holds?(results, detail)
          nobody, answer = results[2], answer_of(results[0])
          return [] of Detection if !Evidence.answered?(nobody) || answer_of(nobody).anyones?(answer)
          [finding(plan, detail, answer, 0)]
        rescue
          [] of Detection
        end

        private def finding(plan : Plan, detail : Store::FlowDetail, answer : CsrfAnswer, taken : Int32) : Detection
          token = plan.params.first.name
          Detection.new(info.id, Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible CSRF: the POST also works as a link (GET)", Writes.severity(detail, answer),
            "GET with the fields in the query#{" and no #{token[0, 30]}" unless token.empty?}: #{answer.status} as captured"[0, 120],
            detail.row.id, leg: taken)
        end

        # Whether the link got the captured answer and, once it is there, the control without fields another.
        private def holds?(results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          captured = captured_answer(detail) || return false
          return false unless Evidence.answered?(results[0]) && answer_of(results[0]).as_captured?(captured)
          return false if only_read?(detail, answer_of(results[0]))
          bare = results[1]? || return true
          Evidence.answered?(bare) && !answer_of(bare).as_captured?(captured)
        end

        # The tokens of the request, which may have none.
        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Tokens}?
          surface, req = post(detail, opts) || return nil
          return nil if Writes.reads?(surface, captured_answer(detail)) || IN_PATH.matches?(surface.path)
          every, cookies = surface.slots + surface.numbers, cookie_values(req)
          return nil if every.any? { |slot| PAGE_STATE.includes?(slot.name.downcase) }
          own = every.reject(&.loc.query?)
          return nil if own.empty? || own.any?(&.nested)
          slots = surface.slots.select { |slot| (guard?(slot, cookies) && !slot.nested) || maybe?(slot) }
          return nil if (every - slots).any? { |slot| private?(slot) }
          headers = req.headers.select { |header| token?(header.name, header.value) }.map { |header| {header.name, header.value.strip} }.to_a
          tokens = Tokens.new(slots, headers)
          {surface, tokens} if fields(detail, surface, tokens)
        end

        # What no address should have.
        private def private?(slot : InsertionPoints::Slot) : Bool
          return true if SecretParams.secret?(slot.key) && !GIVEN.matches?(slot.name)
          name, digits = Writes.apart(slot.name.scrub), slot.value.count("0-9")
          (digits >= 12 && CARD.matches?(name)) || (digits.in?(3..9) && CODE.matches?(name))
        end

        # The fields of the body as a query, nil where one cannot stand in it, as a space or a `#` that a form
        # of the page's own making left as it is.
        private def fields(detail : Store::FlowDetail, surface : InsertionPoints::Surface, tokens : Tokens) : String?
          own = (surface.slots + surface.numbers).reject(&.loc.query?)
          text = if own.all?(&.loc.form?)
                   pairs_without(String.new(detail.request_body || Bytes.empty), tokens.slots.select(&.loc.form?))
                 else
                   return nil if own.any?(&.loc.multipart?) && FILE.matches?(Utf8.text(detail.request_body || Bytes.empty))
                   (own - tokens.slots).join('&') { |slot| "#{URI.encode_www_form(slot.name)}=#{URI.encode_www_form(slot.value)}" }
                 end
          text unless text.empty? || text.bytesize > MAX_QUERY || text.includes?('#') || !Proxy::Codec::Http1.request_token_safe?(text)
        end

        private FILE = Utf8.tolerant(/;\s*filename\*?=/i)

        # The captured path and query with `fields`, as a browser asks for a link on another site.
        private def as_link(detail : Store::FlowDetail, tokens : Tokens, fields : String) : Bytes
          path, query = split_target(Active.origin_form(Proxy::Codec::Http1.parse_request_line(detail.request_head)[1]))
          query = {pairs_without(query, tokens.slots.select(&.loc.query?)), fields}.reject(&.empty?).join('&')
          rebuild(detail.request_head, nil) do |lines|
            version = lines[0].split(' ')[2]? || "HTTP/1.1"
            kept = lines[1..].select { |line| CrossSite::BROWSER_HEADERS.includes?(header_name(line)) }
            lines.clear
            lines << "GET #{path}#{"?#{query}" unless query.empty?} #{version}"
            lines.concat(kept).concat(CrossSite::NAVIGATION) << "Referer: #{CrossSite::ORIGIN}/"
          end
        end
      end
    end
  end
end
