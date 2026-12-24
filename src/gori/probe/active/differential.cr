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

        # `names_buster`: the page prints the cache buster's own name (an API that echoes its query).
        record Page, status : Int32, simhash : UInt64, shape : Int64, size : Int32, names_buster : Bool = false do
          def near?(other : Page) : Bool
            status == other.status && Discover::Fingerprint.hamming(simhash, other.simhash) <= SIMHASH_DISTANCE
          end

          def same_shape?(other : Page) : Bool
            status == other.status && shape == other.shape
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

        # `exact`: both baselines had this shape.
        record Baseline, page : Page, exact : Bool do
          def oracle?(like : Page, unlike : Page) : Bool
            return true if like.near?(page) && !unlike.near?(page)
            exact && like.same_shape?(page) && !unlike.same_shape?(page)
          end

          # Whether the `unlike` legs of a candidate's two pairs are one page, by the measure that
          # told them from this one. A query that finds nothing finds it twice; two draws from a
          # page's own random block differ.
          def one_answer?(unlike : Page, again : Page) : Bool
            return unlike.same?(again) unless exact && (unlike.near?(page) || again.near?(page))
            unlike.same_shape?(again)
          end

          # Whether the captured request still gets this page under URLs no cache has seen. A cache
          # in front of a page that varies by itself hands both baselines one stored copy, so they
          # agree, while every probe, whose URL is new, gets a render of its own. A server that
          # answers the added parameter itself (`Page#refused?`), or prints it, says nothing about
          # that as long as all the answers are the same.
          def held?(controls : Array(Page)) : Bool
            first = controls.first? || return false
            return false unless controls.all? { |other| alike?(first, other) }
            alike?(first, page) || first.names_buster || first.refused?(page)
          end

          private def alike?(a : Page, b : Page) : Bool
            exact ? a.same_shape?(b) : a.near?(b)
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
            next page(status, text.to_slice) unless BUSTER_NAME.matches?(text)
            shown = text.gsub(BUSTER, "")
            page(status, shown.to_slice).copy_with(names_buster: BUSTER_NAME.matches?(shown))
          end
        end

        private ANSWERS = Recent({Int32, String}, Page).new(8)

        # `body` without `path`, in the spellings a page prints it in: as sent, inside a JSON string, in
        # the query of a link, HTML-escaped, and its last segment alone. A page that names what was
        # asked for (a sign-in link with `?next=`, "admin was not found") is else a new page per path.
        # `instead` takes its place, spelled the same way.
        def self.without_path(body : String, path : String, instead : String = "") : String
          spelled = SPELLINGS.map { |spell| {spell.call(path), spell.call(instead)} }
          (spelled.to_a << {path.lchop('/'), ""} << {path.rpartition('/')[2], ""}).each do |(shown, other)|
            next if shown.bytesize < 3 || AsciiBytes.index(body.to_slice, shown.to_slice).nil?
            body = body.gsub(shown, other)
          end
          body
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

        # A quoted value that is one generated token: a CSP nonce, a CSRF token, a request id. In
        # base64url a `-` or `_` splits the token at another place every time, so neither measure
        # folds it, and on a short page it outweighs the text.
        GENERATED = /(["'])(?=[A-Za-z0-9+\/_=-]*[0-9A-Z])[A-Za-z0-9+\/_=-]{16,}\1/

        # `body` without those values, for a comparison that asks whether two requests got one page
        # rather than which rows it holds.
        def self.steady(body : Bytes) : Bytes
          String.new(body).scrub.gsub(GENERATED, "''").to_slice
        end

        # nil when the endpoint does not answer the same request the same way twice: a page that
        # varies by itself cannot support a difference test.
        def self.baseline(a : Page, b : Page) : Baseline?
          Baseline.new(a, a.same_shape?(b)) if a.near?(b)
        end
      end
    end
  end
end
