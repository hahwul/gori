require "../../repeater/engine"
require "../../discover/fingerprint"
require "../../fuzz/shape"
require "./evidence"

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

        record Page, status : Int32, simhash : UInt64, shape : Int64 do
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
        end

        # `exact`: both baselines had this shape.
        record Baseline, page : Page, exact : Bool do
          def oracle?(like : Page, unlike : Page) : Bool
            return true if like.near?(page) && !unlike.near?(page)
            exact && like.same_shape?(page) && !unlike.same_shape?(page)
          end
        end

        # `text` is `body` without the probe's own echo, when the caller can take it out: a page
        # that prints the search term back would otherwise never have the baseline's shape.
        def self.page(status : Int32, body : Bytes, text : Bytes = body) : Page
          Page.new(status, Discover::Fingerprint.simhash(body, skip_mixed_tokens: false),
            Fuzz::Shape.compute(200, nil, nil, false, false, Bytes.empty, text, Fuzz::Shape::NO_NEEDLES, Int32::MAX))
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
