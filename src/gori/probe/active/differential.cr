require "html"
require "uri"
require "../../ascii_bytes"
require "../../repeater/engine"
require "../../discover/fingerprint"
require "../../fuzz/shape"
require "../../utf8"
require "../../proxy/codec/http1"
require "../../repeater/flow_request"
require "./evidence"
require "./recent"

module Gori
  module Probe
    module Active
      # The true/false comparison `sqli_boolean_based` and `nosql_operator_injection` share: does
      # one leg answer like the captured request while its opposite answers differently?
      #
      # Two measures, and either one can carry the answer:
      #   * SimHash, within SIMHASH_DISTANCE. It ignores numbers, ids and small edits, so it holds
      #     on a page that varies a little by itself, and it sees only a large change: on a page
      #     above two or three KB, a missing result row moves it by less than the radius.
      #   * `Fuzz::Shape` equality, which sees one missing row on a page of any size. It is asked
      #     only when the two baselines had the same shape, that is, when the page answers itself
      #     word for word once numbers, ids and dates are normalised.
      module Differential
        # The crawler's default (`Discover::Options#simhash_distance`), reused so the calibrations
        # agree on what "the same page" means.
        SIMHASH_DISTANCE = 3

        # How far apart two pages are, in bits of their SimHash; all of them when the status differs.
        def self.distance(a : Page, b : Page) : Int32
          return 64 unless a.status == b.status
          Discover::Fingerprint.hamming(a.simhash, b.simhash)
        end

        # `names_buster`: the page prints the cache buster's own name (an API that echoes its query).
        # `error`: the kind of error message it shows, for a rule that reads one.
        record Page, status : Int32, simhash : UInt64, shape : Int64, size : Int32, names_buster : Bool = false,
          error : String? = nil do
          def near?(other : Page) : Bool
            status == other.status && error == other.error &&
              Discover::Fingerprint.hamming(simhash, other.simhash) <= SIMHASH_DISTANCE
          end

          def same_shape?(other : Page) : Bool
            status == other.status && error == other.error && shape == other.shape
          end

          # What is left to compare on a page that words itself anew every time.
          def same_outcome?(other : Page) : Bool
            status == other.status && error == other.error
          end

          # Either measure. On a short page one new token moves the SimHash past the radius while
          # the shape, which folds ids, stays; on a long page an edit changes the shape alone.
          def same?(other : Page) : Bool
            near?(other) || same_shape?(other)
          end

          # Not `page`, and for a reason of its own: the server refused a parameter it does not know,
          # redirected to the URL without it, or put it in the query and found nothing.
          def refused?(page : Page) : Bool
            status != page.status || size < page.size // 2
          end
        end

        # `exact`: both baselines had this shape. `steady`: they were near each other too, and on an `exact`
        # page they had one SimHash, since a new token on a short page moves it by a few bits or by many as
        # luck has it. There the shape tells, or both measures at once. A page that varies a little is `steady` alone.
        # One that is neither is `coarse`, so only the status and the error message tell one answer from
        # another. Those tell on any page but an `exact` and `steady` one when they differ (`by_outcome?`):
        # a few words drawn anew put one render in five outside the radius, and a 500 needs no look at them.
        record Baseline, page : Page, exact : Bool, steady : Bool = true do
          def self.between(page : Page, again : Page) : Baseline
            exact = page.same_shape?(again)
            new(page, exact, steady: exact ? page.simhash == again.simhash : page.near?(again))
          end

          def coarse : Bool
            !exact && !steady
          end

          # Can `unlike` be the odd leg of a pair, whatever the baselines and the other leg say?
          def self.moved?(page : Page, unlike : Page) : Bool
            !unlike.near?(page) || !unlike.same_shape?(page)
          end

          def oracle?(like : Page, unlike : Page) : Bool
            apart?(like, unlike) || marked?(like, unlike)
          end

          # Whether the like leg got this page and the unlike one another.
          def apart?(like : Page, unlike : Page) : Bool
            return like.same_outcome?(page) && !unlike.same_outcome?(page) if by_outcome?(unlike)
            return true if exact && like.same_shape?(page) && !unlike.same_shape?(page)
            return false unless like.near?(page) && far?(unlike)
            # Two legs that got one page tell nothing, however near one of them came to this one.
            exact || !like.same_shape?(unlike)
          end

          # A page that marks what it was asked for (`<option selected>`, `class="active"`) has no mark for any
          # other value, so on a long one both legs are near it and neither is it. The like one lacks a word, the
          # unlike one its rows. Whoever asks takes care that the like one is the same page every time.
          def marked?(like : Page, unlike : Page) : Bool
            return false unless exact && like.near?(page) && !like.same_shape?(page)
            return false if unlike.same_shape?(page) || unlike.same_shape?(like)
            lost, rows = (like.size - page.size).abs, (unlike.size - page.size).abs
            lost * MARK < rows && rows - lost >= ROW
          end

          # How many times as much as the mark the rows have to be, and by how many bytes more. Sizes may cancel
          # out: a page that shows the words of a search has a few more for one leg than for the other.
          MARK =  4
          ROW  = 64

          # The same by the measures that these baselines allow.
          def unlike?(unlike : Page) : Bool
            return !unlike.same_outcome?(page) if by_outcome?(unlike)
            (exact && !unlike.same_shape?(page)) || (steady && !unlike.near?(page))
          end

          # Whether `like` can be the even leg of a pair, whatever the other one says.
          def like?(like : Page) : Bool
            return true if like.near?(page) || (exact && like.same_shape?(page))
            !(exact && steady) && like.same_outcome?(page)
          end

          # Whether the `unlike` legs of two of a candidate's pairs are one page, by the measure that
          # told them from this one. A query that finds nothing finds it twice; two draws from a
          # page's own random block differ.
          def one_answer?(unlike : Page, again : Page) : Bool
            return unlike.same_outcome?(again) if by_outcome?(unlike)
            return unlike.same?(again) unless exact && (unlike.near?(page) || again.near?(page))
            unlike.same_shape?(again)
          end

          # Whether the captured request still gets this page under URLs no cache has seen. A cache
          # in front of a page that varies by itself hands both baselines one stored copy, so they
          # agree, while every probe, whose URL is new, gets a render of its own. A server that
          # answers the added parameter itself (`Page#refused?`), or prints it, says nothing about
          # that as long as all the answers are the same. Asked by a measure that told `unlike` from
          # this page: the shape alone where nothing coarser did.
          def held?(controls : Array(Page), unlike : Page) : Bool
            first = controls.first? || return false
            return false unless controls.all? { |other| alike?(first, other, unlike) }
            alike?(first, page, unlike) || first.names_buster || first.refused?(page)
          end

          private def by_outcome?(unlike : Page) : Bool
            coarse || (!(exact && steady) && !unlike.same_outcome?(page))
          end

          private def alike?(a : Page, b : Page, unlike : Page) : Bool
            return a.same_outcome?(b) if by_outcome?(unlike)
            return true if exact && !unlike.same_shape?(page) && a.same_shape?(b)
            far?(unlike) && a.near?(b)
          end

          # Whether the SimHash tells `unlike` from this page. One that varies by itself has a word now and then
          # that no shape folds, so it takes the shape as well there.
          private def far?(unlike : Page) : Bool
            !unlike.near?(page) && (steady || (exact && !unlike.same_shape?(page)))
          end
        end

        def self.page(status : Int32, body : Bytes) : Page
          Page.new(status, Discover::Fingerprint.simhash(body, skip_mixed_tokens: false),
            Fuzz::Shape.compute(200, nil, nil, false, false, Bytes.empty, body, Fuzz::Shape::NO_NEEDLES, Int32::MAX), body.size)
        end

        # The cache buster as a page that prints its own address shows it: with the separator
        # behind it when there is one (a canonical link sorts it to the front), else the one before.
        BUSTER = begin
          separator = %q((?:&(?:amp;|#0?38;)?|%26|\\u0026))
          pair = "#{Repeater::FlowRequest::CACHE_BUST_PARAM}(?:=|%3D|&#x3D;|\\\\u003d)[0-9a-f]{16}"
          Utf8.tolerant(/#{pair}#{separator}|(?:[?]|%3F|#{separator})#{pair}(?!#{separator})/i)
        end

        BUSTER_NAME = Utf8.tolerant(/#{Repeater::FlowRequest::CACHE_BUST_PARAM}/)

        def self.without_buster(body : Bytes) : Bytes
          text = Utf8.text(body)
          BUSTER_NAME.matches?(text) ? text.gsub(BUSTER, "").to_slice : body
        end

        # The `Page` of an answer. `text` is its decoded body as text, without the probe's own echo
        # when the caller can take it out. Where a 3xx leads is part of the page: a login answers
        # `/home` or `/login?error=1` with the same empty body.
        def self.answer(status : Int32, head : Bytes, text : String) : Page
          text = "#{destination(head)}\n#{text}" if (300..399).includes?(status)
          ANSWERS.fetch({status, text}) do
            shown = without_tokens(text)
            next page(status, shown.to_slice) unless BUSTER_NAME.matches?(shown)
            shown = shown.gsub(BUSTER, "")
            page(status, shown.to_slice).copy_with(names_buster: BUSTER_NAME.matches?(shown))
          end
        end

        private ANSWERS = Recent({Int32, String}, Page).new(8)

        # `body` without `path`, in the spellings a page prints it in: as sent, inside a JSON string, in
        # the query of a link, HTML-escaped, and its last segment alone. A page that names what was
        # asked for (a sign-in link with `?next=`, "admin was not found") is else a new page per path.
        # `instead` takes its place, spelled the same way.
        def self.without_path(body : String, path : String, instead : String = "") : String
          without_name(without_whole(body, path, instead), path)
        end

        # `body` without any of `paths`. The last segment of one may end another, which would then stay in
        # part, so those go last.
        def self.without_paths(body : String, paths : Array(String)) : String
          body = paths.reduce(body) { |rest, path| without_whole(rest, path, "") }
          paths.reduce(body) { |rest, path| without_name(rest, path) }
        end

        private def self.without_whole(body : String, path : String, instead : String) : String
          spelled = SPELLINGS.map { |spell| {spell.call(path), spell.call(instead)} }
          (spelled.to_a << {path.lchop('/'), ""}).reduce(body) { |rest, (shown, other)| swapped(rest, shown, other) }
        end

        private def self.without_name(body : String, path : String) : String
          swapped(body, path.rpartition('/')[2], "")
        end

        private def self.swapped(body : String, shown : String, other : String) : String
          return body if shown.bytesize < 3 || AsciiBytes.index(body.to_slice, shown.to_slice).nil?
          body.gsub(shown, other)
        end

        private SPELLINGS = {
          ->(path : String) { path },
          ->(path : String) { path.gsub("/", "\\/") },
          ->(path : String) { path.gsub("/", "\\u002F") },
          ->(path : String) { path.gsub("/", "&#x2F;") },
          ->(path : String) { HTML.escape(path) },
          ->(path : String) { URI.encode_www_form(path) },
        }

        # The part of `text` that `base` does not hold at the same distance from either end, with
        # `margin` bytes on both sides. A word of at most `margin` bytes that is in `text` and not in
        # `base` is in this part, and most answers to a probe differ from the page by one line.
        def self.changed(text : Bytes, base : Bytes, margin : Int32) : Bytes
          shared = {text.size, base.size}.min
          head = 0
          while head &+ BLOCK <= shared && text[head, BLOCK] == base[head, BLOCK]
            head &+= BLOCK
          end
          while head < shared && text.unsafe_fetch(head) == base.unsafe_fetch(head)
            head &+= 1
          end
          left = shared - head
          tail = 0
          while tail &+ BLOCK <= left && text[text.size - tail - BLOCK, BLOCK] == base[base.size - tail - BLOCK, BLOCK]
            tail &+= BLOCK
          end
          while tail < left && text.unsafe_fetch(text.size - tail - 1) == base.unsafe_fetch(base.size - tail - 1)
            tail &+= 1
          end
          from = {head - margin, 0}.max
          text[from...{text.size - tail + margin, text.size}.min]
        end

        private BLOCK = 64

        # The path of `Location` and the names of its query parameters. Their values are state
        # tokens, return addresses and the probe's own echo.
        private def self.destination(head : Bytes) : String
          location = Proxy::Codec::Http1.parse_response_head(head).headers.get?("Location") || return ""
          path, _, query = location.scrub.partition('#')[0].partition('?')
          "#{path}?#{query.split('&').map(&.partition('=')[0]).join('&')}"
        rescue
          ""
        end

        # Words and numbers with a separator between any two. No run of capitals as long as a token.
        private WORDS = begin
          word = "(?:[A-Z]{2,15}|[A-Z]?[a-z]{2,20}(?:[A-Z][a-z]{2,20}){0,8})[0-9]{0,6}|[A-Za-z]?[0-9]{1,10}"
          "\\/?(?:#{word})(?:[\\/_-]+(?:#{word})){0,20}\\/?"
        end

        # A quoted value that is one generated token: a CSP nonce, a CSRF token, a request id. In
        # base64url a `-` or `_` splits the token at another place every time, so neither measure
        # folds it, and on a short page it outweighs the text. The signed kind (itsdangerous, a JWT)
        # has two more parts, each behind a dot. Not a value made of words (`SUBSCRIPTION_NOT_FOUND`,
        # `/account/overview-v2`, `paymentDeclined`), which may be all that tells two answers apart.
        GENERATED = Utf8.tolerant(/(["'])(?=[A-Za-z0-9+\/_=-]*[0-9A-Z])(?!#{WORDS}\1)[A-Za-z0-9+\/_=-]{16,}(?:\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{16,})?\1/)

        # `body` without those values, as text a regex can read.
        def self.steady(body : Bytes) : Bytes
          without_tokens(String.new(body).scrub).to_slice
        end

        def self.without_tokens(text : String) : String
          text = text.gsub(GENERATED, "''")
          BARE_NONCE.matches?(text) ? text.gsub(BARE_NONCE, "nonce=") : text
        end

        # The nonce of a minified page, which has no quotes.
        private BARE_NONCE = Utf8.tolerant(/\bnonce=[A-Za-z0-9+\/_-]{8,}={0,2}/)

        # nil when the endpoint answers the same request with another status or error the second time.
        # One whose page alone varies keeps the comparison of those two.
        def self.baseline(a : Page, b : Page) : Baseline?
          Baseline.between(a, b) if a.same_outcome?(b)
        end
      end
    end
  end
end
