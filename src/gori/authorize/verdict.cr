require "digest/sha256"
require "../repeater/engine"
require "../discover/fingerprint"
require "../plural"
require "../proxy/codec/content_decode"
require "./barrier"
require "./content"
require "./envelope"
require "./redirect"
require "./refusal"
require "../sign_in"

module Gori
  module Authorize
    # A response reduced to the facts a verdict compares: its status, its decoded body size, a
    # digest that says whether two bodies are identical, and a fingerprint that says whether
    # they are similar. The body is DECODED first (gzip/deflate/br/chunked) — a SimHash over
    # compressed bytes is meaningless, since a small content change scrambles the whole
    # compressed stream, and one body compressed twice need not give the same bytes.
    struct ResponseSummary
      getter status : Int32?
      getter size : Int64?    # decoded body size (nil = no body / send error)
      getter simhash : UInt64 # 0 when there is no body to hash
      getter error : String?  # send failure (TLS/DNS/timeout/refused); nil on a real reply
      # `Location`, when the response carried one. A redirect's WHOLE content is this header:
      # its body is usually empty, so two 3xx replies compare as identical no matter where
      # they send the client. See `Judge.redirect_verdict`.
      getter location : String?
      # What the HEAD says about an entity that was NOT transmitted. Read only when the body
      # is absent by protocol (`entity_suppressed?`) — there the emptiness carries no
      # information and these two are the only description of the resource on the wire.
      getter content_length : Int64?
      getter etag : String?
      # The REQUEST was a HEAD. A property of the request, not the response, so it has to be
      # carried in: a HEAD reply never has a body no matter what it is describing.
      getter? head_request : Bool
      # SHA-256 of the decoded body. nil when there is no body, or when nobody computed one:
      # then nothing can be called identical to it.
      getter digest : Bytes?
      # `location` as an absolute URL, when the URL it answers is known.
      getter landing : URI?
      # A redirect to the URL it answers, give or take the scheme, a `www.` and a trailing slash:
      # a cookie, HTTPS or slash bounce. It says nothing about who may read the page.
      getter? returns_here : Bool

      # The body is JSON with nothing in it (`Envelope#blank?`), or says that the request failed
      # without saying it is about the requester.
      getter? blank : Bool
      getter? failed : Bool

      @refusal : String?
      @barrier : String?

      def initialize(@status : Int32?, @size : Int64?, @simhash : UInt64, @error : String? = nil,
                     @location : String? = nil, @content_length : Int64? = nil,
                     @etag : String? = nil, @head_request : Bool = false,
                     @digest : Bytes? = nil, *, @refusal : String? = nil,
                     @barrier : String? = nil, @blank : Bool = false, @failed : Bool = false,
                     @landing : URI? = nil, @returns_here : Bool = false)
        @landing ||= Redirect.parse(@location)
      end

      # This summary with a refusal only the caller could see (`Engine` holds the capture).
      def refused(why : String) : ResponseSummary
        ResponseSummary.new(@status, @size, @simhash, @error, @location, @content_length, @etag,
          @head_request, @digest, refusal: why, barrier: @barrier, blank: @blank, failed: @failed,
          landing: @landing, returns_here: @returns_here)
      end

      # Could this response have carried a body at all? A HEAD reply and a `304 Not Modified`
      # describe an entity they deliberately do NOT send, so "both bodies were empty" says
      # nothing whatsoever about whether the two identities were served the same resource.
      #
      # Nor does a `101`: what the socket carries starts after it.
      #
      # A `204`/`205` is deliberately NOT here: there the emptiness IS the entity — the action
      # succeeded and returned nothing — so two matching 204s remain the same evidence they
      # always were (see `Judge.identical?`).
      def entity_suppressed? : Bool
        @head_request || @status == 304 || @status == 101
      end

      # Was this response a refusal or a fault rather than the resource? 4xx and 5xx both
      # answer "the requester did not get the thing", which is the only question a BASELINE
      # has to answer before any other row may be judged against it (see `Judge.verdict`).
      # nil — no parseable status line — is not a denial: that is an errored exchange, and
      # `error` already speaks for it.
      #
      # A `refusal`, a `barrier` and a failure in the body are the same fact under a 2xx or 3xx status.
      def denied? : Bool
        s = @status
        return false unless s
        s >= 400 || !denial.nil?
      end

      # `denied?` in words, as a predicate; nil when the status is all there is to say.
      def denial : String?
        barrier || refusal || (FAILED_NOTE if @failed)
      end

      FAILED_NOTE = "answered with an error in its body"

      # How a response that is not a 4xx/5xx still turned the requester away, as a predicate
      # ("was redirected to a sign-in page"); nil when nothing says it did.
      def refusal : String?
        return @refusal if @refusal
        return nil unless @status.try(&.//(100)) == 3
        "was redirected to a sign-in page" if @landing.try { |uri| SignIn.page?(uri.path) }
      end

      # Does it say that nobody is signed in: a 401, the same in its body or as a gRPC status, or a
      # redirect to a sign-in page?
      def unauthenticated? : Bool
        return true if @status == 401 || @refusal.try { |said| UNAUTHENTICATED.any? { |sign| said.includes?(sign) } }
        @status.try(&.//(100)) == 3 && (@landing.try { |uri| SignIn.page?(uri.path) } || false)
      end

      UNAUTHENTICATED = {"error code 401 in its body", "gRPC status 16 ("}

      # What this answer is about when it is not the requester (`Barrier`), as a predicate.
      def barrier : String?
        return @barrier if @barrier
        "answered #{@status}, which says the server was busy, not that access was refused" if transient?
      end

      # The server was busy or a hop was down. 520 to 530 are Cloudflare's, for an origin it cannot
      # reach.
      def transient? : Bool
        s = @status || return false
        s.in?(408, 425, 429, 502, 503, 504) || 520 <= s <= 530
      end

      # The body as the site wrote it, or nil when there is none.
      def self.decoded_body(result : Repeater::Result) : Bytes?
        return nil unless result.ok?
        decoded, _ = Proxy::Codec::ContentDecode.decode(result.head, result.body)
        body = decoded || result.body
        body.try(&.empty?) ? nil : body
      end

      # From a live send. `Repeater::Result` carries the raw head and the send error, `body` is
      # its body decoded, and `url` is what the request asked for. `alike` is the summary of an
      # answer with this same body, whose hashes are then not worked out again.
      def self.of(result : Repeater::Result, head_request : Bool = false, *, url : String? = nil,
                  body : Bytes? = decoded_body(result), alike : ResponseSummary? = nil) : ResponseSummary
        return new(nil, nil, 0_u64, error: result.error) unless result.ok?
        status = status_of(result.head)
        location = header_of(result, "location")
        length = header_of(result, "content-length").try(&.strip.to_i64?)
        etag = header_of(result, "etag").try(&.strip.presence)
        size = body.try(&.size.to_i64) || 0_i64
        hash = alike.try(&.simhash) || (body ? Discover::Fingerprint.simhash(body, skip_mixed_tokens: false) : 0_u64)
        said = body.try { |b| Envelope.read(b) } if status.try(&.//(100)) == 2
        refusal, barrier = turned_away(status, result.head, body, said)
        landing = Redirect.resolve(url, location)
        new(status, size, hash, location: location, content_length: length, etag: etag,
          head_request: head_request, digest: alike.try(&.digest) || body.try { |b| Digest::SHA256.digest(b) },
          refusal: refusal, barrier: barrier, blank: said.try(&.blank?) || false, failed: said.try(&.failed?) || false,
          landing: landing, returns_here: Redirect.same_page?(url, landing))
      end

      # {refusal, barrier}
      private def self.turned_away(status : Int32?, head : Bytes, body : Bytes?, said : Envelope?) : {String?, String?}
        return {nil, nil} unless status
        if call = Barrier.grpc(head, body)
          return Barrier::GRPC_BUSY.includes?(call[0]) ? {nil, call[1]} : {call[1], nil}
        end
        return {nil, "answered #{status} with a load limit in its body, not a refusal"} if said.try(&.busy?)
        {said.try(&.refusal).try { |what| "answered #{status} #{what} in its body" }, Barrier.of(status, head, body)}
      end

      # One header from a finished send. The parsed `RawResponse` when the sender produced one,
      # else a scan of the raw head — a `Repeater::Result` built without a parse (an h2 bridge,
      # a hand-built one in a spec) still has its bytes, and reading only the parsed half made
      # every field below silently nil for it.
      private def self.header_of(result : Repeater::Result, name : String) : String?
        if resp = result.response
          if v = resp.headers.get?(name)
            return v
          end
        end
        head_header(result.head, name)
      end

      # First `name:` field value in a raw response head, case-insensitively. Byte-level and
      # line-oriented for the same reason `ResponseSummary.status_of` is: a head off a socket
      # need not be valid UTF-8.
      private def self.head_header(head : Bytes, name : String) : String?
        return nil if head.empty?
        target = name.downcase
        start = 0
        first = true
        i = 0
        while i <= head.size
          if i == head.size || head.unsafe_fetch(i) == 0x0a_u8
            stop = i
            stop -= 1 if stop > start && head.unsafe_fetch(stop - 1) == 0x0d_u8
            line = String.new(head[start, stop - start])
            return nil if !first && line.empty? # end of the head
            if !first && (ci = line.index(':')) && line[0, ci].strip.downcase == target
              return line[(ci + 1)..].strip
            end
            first = false
            start = i + 1
          end
          i += 1
        end
        nil
      end

      # The numeric status from a response head, or nil when the head has no parseable status
      # line (an errored/empty exchange). Byte-level and bounded: `HTTP/1.1 200 OK` → 200.
      def self.status_of(head : Bytes) : Int32?
        return nil if head.empty?
        # Find the first space, then read up to three digits after it.
        sp = head.index(0x20_u8)
        return nil unless sp
        i = sp + 1
        n = {head.size, i + 8}.min
        digits = [] of UInt8
        while i < n
          b = head.unsafe_fetch(i)
          break unless b >= 0x30_u8 && b <= 0x39_u8
          digits << b
          i += 1
        end
        return nil if digits.empty?
        String.new(Slice.new(digits.to_unsafe, digits.size)).to_i?
      end
    end

    # A number, a UUID, a long hex or an opaque token with a digit in it; not `v1`.
    def self.id_like?(value : String) : Bool
      v = value.scrub
      return true if v.matches?(/\A\d+\z/)
      v.size >= 5 && v.matches?(/\d/) && v.matches?(/\A[A-Za-z0-9_.~%=-]+\z/)
    end

    # `values` of a response body, decoded first.
    def self.body_values(head : Bytes?, body : Bytes?, into : Set(Bytes) = Set(Bytes).new) : Set(Bytes)
      decoded, _ = Proxy::Codec::ContentDecode.decode(head, body)
      (decoded || body).try { |bytes| values(bytes, into) }
      into
    end

    # The comparison result for one identity's response against the baseline's.
    #
    # The names are neutral because the SECURITY meaning depends on the identity's intended
    # privilege, which only the operator knows: `Same` on a low-privilege identity is a likely
    # access-control BYPASS, while `Same` on a second admin session is expected. The tab states
    # the comparison; the operator reads the intent.
    enum Verdict
      Same      # status and content match the baseline — same resource served
      Different # clearly differs — a different status class, a redirect elsewhere, a refusal at 200
      Review    # ambiguous — same status but another body, or an answer that decides nothing
      Error     # this identity's send failed, so nothing could be compared
      Baseline  # this row IS the baseline
      # This identity's overlay left the baseline's request byte-for-byte unchanged, so it was
      # NOT sent: its answer would be the baseline's by construction, and judging it `Same`
      # reports a bypass manufactured out of an identity that did nothing (an "anonymous" that
      # strips Cookie/Authorization from a flow authenticated by `X-Api-Key`).
      NoEffect

      def label : String
        case self
        in Same      then "same"
        in Different then "different"
        in Review    then "review"
        in Error     then "error"
        in Baseline  then "baseline"
        in NoEffect  then "no_effect"
        end
      end
    end

    # Decides a `Verdict` from two `ResponseSummary`. Pure and self-contained so it can be
    # spec'd without a socket.
    module Judge
      # Hamming distance under which two decoded bodies count as similar. SimHash of
      # near-identical pages differs by only a bit or two (see `Discover::Fingerprint`); a
      # genuinely different page is far past this.
      SIMILAR_DISTANCE = 3

      # Fractional size band around the baseline within which two bodies can be similar. 10%
      # leaves room for per-request noise (CSRF tokens, timestamps) and still catches real
      # content divergence.
      SIZE_TOLERANCE = 0.10

      # `similar` is the verdict for two bodies that are alike but not identical. The
      # fingerprint cannot tell a page that carries a fresh CSRF token from another user's own
      # record: it skips numbers, so two users' order lists of one shape come out equal. On its
      # own that is not evidence of a bypass, so the operator judges it. A caller that checks
      # the match again with evidence of its own passes `Same`: `ObjectIds.refine` looks for the
      # owner's values, and `CacheDeception` asks for a cache hit and sends a control.
      def self.verdict(baseline : ResponseSummary, other : ResponseSummary, *,
                       similar : Verdict = Verdict::Review) : Verdict
        compare(baseline, other, similar: similar)[0]
      end

      # `verdict`, with the reason when the statuses and sizes beside it do not show one.
      def self.compare(baseline : ResponseSummary, other : ResponseSummary, *,
                       similar : Verdict = Verdict::Review) : {Verdict, String?}
        return {Verdict::Error, nil} if other.error
        # A baseline that itself errored cannot anchor a comparison — treat every other row as
        # needing a manual look rather than asserting same/different against nothing.
        return {Verdict::Review, nil} if baseline.error
        # …and neither can one that was DENIED. Same fact through a different door: a 4xx/5xx
        # baseline means the request this whole run is anchored on never obtained the
        # resource, so "this identity was served what the baseline was served" describes two
        # refusals. `Same` there aggregates the row to BYPASS, and that is the tool shouting
        # BROKEN ACCESS CONTROL about an endpoint that denied EVERY identity including the
        # privileged one — a captured flow that 403s, a 404, or the case an operator hits
        # daily: a baseline slot whose session cookie has expired, which paints the entire run
        # red. The evidence needed to refuse the claim was already on the row (MCP even
        # reported `baseline_status: 403` inside the finding).
        #
        # An expired session answers with a redirect to a sign-in page or a refusal at 200 as
        # often as with a 401 (`ResponseSummary#refusal`). Any other 3xx is judged on where it
        # leads, below: a `302 → /dashboard` is a grant.
        return {Verdict::Review, nil} if baseline.denied?

        bs = status_class(baseline.status)
        os = status_class(other.status)
        return across_classes(baseline, other, bs, os) if bs != os
        return {Verdict::Review, HANDSHAKE_NOTE} if bs == 1

        # BOTH REDIRECTS: where they point is the answer, and it is the only part of a redirect
        # that carries one. The body is empty, so the body rule matched every 3xx pair
        # against every other — and the textbook enforcement pattern, an authenticated
        # `302 → /dashboard` against an anonymous `302 → /login`, came back `Same`. That is not
        # a noisy verdict, it is the finding inverted: the row an operator most needs to read as
        # "access control engaged" was the one painted red as a bypass.
        if bs == 3 && (judged = redirects(baseline, other))
          return judged
        end

        # The baseline was served (checked above) and this answer says, at 200, that it was not.
        if why = other.barrier
          return {Verdict::Review, why}
        end
        if why = other.refusal
          return {Verdict::Different, why}
        end

        # Same status class. Now the body decides. No body on either side (a 204 with an empty
        # entity, a redirect neither side gave a Location) → same class + same emptiness is a
        # match.
        return {Verdict::Same, nil} if identical?(baseline, other)
        return {similar, nil} if similar?(baseline, other)

        # Same status, divergent body: could be a per-user page that legitimately differs, or a
        # tailored "access denied" rendered at 200. The operator judges.
        {Verdict::Review, nil}
      end

      HANDSHAKE_NOTE = "only the WebSocket handshake was compared, not what the socket then carries"
      BOUNCE_NOTE    = "both were only sent to another form of this URL; test the one it leads to"

      def self.leak_note(other : ResponseSummary) : String
        "answered #{other.status}, with the baseline's own page in the body"
      end

      # A different status CLASS (2xx vs 4xx vs 3xx …) is the clearest signal access control
      # engaged: a 200 baseline turning into a 401/403 for this identity is `Different`.
      #
      # But only in ONE DIRECTION, which the rule missed. `Different` aggregates the row to
      # `enforced`, and that word is a claim about the identity under test getting LESS than
      # the baseline. When it got a 2xx and the baseline did not, the opposite happened: a
      # `403 → 200` (the baseline denied, this identity served) and a `304 → 200` (the
      # baseline's conditional GET revalidated, this identity handed the whole entity) are
      # both an identity receiving content the baseline never saw. Painting those green is
      # the worst way this tool can fail, so a same-or-better outcome for the other side is
      # `Review` — the verdict whose meaning is "the operator judges" — and never `Different`.
      #
      # Three more answers are another class and still not a refusal: the baseline's own page
      # under a 3xx or 4xx status (the check ran after the page was written), a server too busy to
      # answer, and a redirect back to the same URL.
      private def self.across_classes(baseline : ResponseSummary, other : ResponseSummary,
                                      bs : Int32, os : Int32) : {Verdict, String?}
        return {Verdict::Review, nil} if os == 2 && bs != 2
        if !no_body?(baseline) && identical?(baseline, other)
          return {Verdict::Review, leak_note(other)}
        end
        if why = other.barrier
          return {Verdict::Review, why}
        end
        if other.returns_here?
          return {Verdict::Review, "was redirected back to this same URL, which is not a refusal"}
        end
        {Verdict::Different, nil}
      end

      # Is `Review` the answer only because the two bodies are similar rather than identical?
      # The one review a surface can explain with a count of what differs.
      def self.similar_only?(baseline : ResponseSummary, other : ResponseSummary) : Bool
        verdict(baseline, other).review? && verdict(baseline, other, similar: Verdict::Same).same?
      end

      # What separates two similar answers, for the row that says `review`. A page with a fresh
      # token differs in one or two values and another user's record in many, which is the first
      # thing to know before opening both.
      def self.similar_note(baseline : Set(Bytes), other : Set(Bytes)) : String
        n = {(other - baseline).size, (baseline - other).size}.max
        return "similar, not identical: the same values in another order or spacing" if n.zero?
        changed_note(n)
      end

      def self.changed_note(n : Int32) : String
        "similar, not identical: #{Gori.plural(n, "value")} #{n == 1 ? "differs" : "differ"} from the baseline's"
      end

      # Two 3xx responses, judged on their `Location`. Nil when neither sent the header, so there
      # is nothing to compare and the body logic is still the best available answer.
      #
      # Three outcomes, not two, and the middle one is the point. The same place is `Same` and a
      # different DESTINATION is `Different` — `/dashboard` against `/login` is access
      # control engaging. But two redirects to the same resource that differ in their query
      # (`/dashboard?sid=A` against `/dashboard?sid=B`, a per-session token in the URL) sent
      # BOTH identities into the protected area, and calling that `Different` aggregates the
      # row to `enforced` and makes the finding vanish. A missed bypass is the one direction
      # this tool must not fail in, so a same-resource difference is `Review` — the verdict
      # whose whole meaning is "the operator judges". So is one in an id alone.
      private def self.redirects(baseline : ResponseSummary, other : ResponseSummary) : {Verdict, String?}?
        return nil if baseline.location.nil? && other.location.nil?
        return {Verdict::Review, "only one of the two redirects says where to"} if baseline.location.nil? || other.location.nil?
        return {Verdict::Review, BOUNCE_NOTE} if baseline.returns_here? && other.returns_here?
        return {Verdict::Same, nil} if baseline.location == other.location
        landings(baseline.landing, other.landing)
      end

      private def self.landings(from : URI?, to : URI?) : {Verdict, String?}
        return {Verdict::Different, nil} unless from && to
        return {Verdict::Same, nil} if Redirect.same?(from, to)
        return {Verdict::Review, nil} if Redirect.same_destination?(from, to)
        return {Verdict::Review, "the two redirects differ only in an id"} if Redirect.same_but_for_ids?(from, to)
        {Verdict::Different, nil}
      end

      # Whether two decoded bodies are the same bytes, or both empty.
      private def self.identical?(a : ResponseSummary, b : ResponseSummary) : Bool
        # A body that could not be sent is not a body that matched. See `suppressed_matches?`.
        return suppressed_matches?(a, b) if a.entity_suppressed? || b.entity_suppressed?
        return true if no_body?(a) && no_body?(b)
        da, db = a.digest, b.digest
        !da.nil? && da == db
      end

      private def self.no_body?(s : ResponseSummary) : Bool
        size = s.size
        size.nil? || size == 0
      end

      # Whether two decoded bodies are alike: within SimHash distance AND size band. Both guards
      # matter: SimHash skips numeric/hex tokens, so two differently-sized pages can hash close;
      # the size band catches that.
      private def self.similar?(a : ResponseSummary, b : ResponseSummary) : Bool
        return false if a.entity_suppressed? || b.entity_suppressed?
        sa, sb = a.size, b.size
        return false if sa.nil? || sb.nil? || sa == 0 || sb == 0
        return false unless Discover::Fingerprint.hamming(a.simhash, b.simhash) <= SIMILAR_DISTANCE
        larger = {sa, sb}.max
        smaller = {sa, sb}.min
        (larger - smaller).to_f <= larger.to_f * SIZE_TOLERANCE
      end

      # Two responses whose body the PROTOCOL forbade — a HEAD request, a `304 Not Modified`
      # (see `ResponseSummary#entity_suppressed?`). "Both bodies were empty" is true of every
      # such pair and means nothing: the entity exists on both sides and neither was sent.
      # Reading it as a content match made `Same` — and so `BYPASS` — the automatic answer for
      # a whole response family, and HEAD is in `Passive::SAFE_METHODS`, so passive replay
      # painted ordinary endpoints red without anyone pressing a key.
      #
      # What the two heads DECLARE about the entity is the evidence that is actually there. An
      # `ETag` names the representation, so equal ETags are the same resource and different
      # ETags are not; failing that, an equal `Content-Length` is the same claim about its
      # size. When neither head describes the entity there is nothing to compare, and no match
      # lands the row on `Review` — an operator's look — instead of a manufactured finding.
      #
      # A genuine empty ENTITY (a 204, a `Content-Length: 0` 200) never reaches here: there the
      # emptiness is the resource, and matching emptiness stays the match it always was.
      private def self.suppressed_matches?(a : ResponseSummary, b : ResponseSummary) : Bool
        ea, eb = a.etag, b.etag
        return ea == eb if ea && eb
        ca, cb = a.content_length, b.content_length
        return ca == cb if ca && cb
        false
      end

      # The hundreds digit of a status (2 for 2xx, 4 for 4xx …), or 0 when there is none. The
      # class, not the exact code, is what separates "served" from "denied" from "redirected".
      private def self.status_class(status : Int32?) : Int32
        s = status
        return 0 unless s
        s // 100
      end
    end
  end
end
