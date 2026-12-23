module Gori
  module Dom
    # One thing a hooked page reported, as the store takes it. Every text in it is page-authored,
    # so it is already bounded and valid UTF-8 (`Report.parse`), and none of it is proof: a page
    # can write its own reports.
    #
    #   * a `Sink` entry: `name` the sink, `source` where its value came from (blank when it matched
    #     nothing the page received), `value` what was written
    #   * a `Listener` entry: `name` what its code does with the sender's origin, `value` that code,
    #     `origin` and `message` the last message it was sent
    record Entry,
      kind : Kind,
      # The page's URL without its query and fragment, which is what groups its entries.
      page : String,
      page_url : String,
      name : String,
      source : String,
      # `https://app.test/app.js:4:58`, or blank when the stack named no script.
      location : String,
      value : String,
      # The length of the whole value. `value` holds the part around the match.
      value_size : Int64,
      # `Frame` lines, innermost first.
      stack : String,
      origin : String,
      message : String,
      hits : Int64

    enum Kind
      Sink
      Listener

      def label : String
        to_s.downcase
      end
    end
  end
end
