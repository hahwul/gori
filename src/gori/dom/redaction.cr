require "../redact"
require "../store"

module Gori
  module Dom
    # `event` with the credentials the project's redaction names replaced, for a surface that
    # prints it.
    #
    # The page has already split a value from its name: `from` holds `hash:access_token` and the
    # value holds the token inside some markup, so the name decides for the whole value. The
    # fragment of the page's URL goes through the same rules, since no other record gori keeps
    # ever sees one. The rest of a URL stays whole, as it does in History.
    def self.redact(event : Store::DomEvent, matcher : Redact::Matcher) : Store::DomEvent
      name = event.kind.sink? ? event.source.partition(':').last : ""
      value = if name.empty?
                matcher.value(event.value).text
              else
                matcher.named_value(name, event.value, [] of Redact::Hit)
              end
      event.copy_with(value: value, message: matcher.value(event.message).text,
        page_url: redact_fragment(event.page_url, matcher))
    end

    private def self.redact_fragment(url : String, matcher : Redact::Matcher) : String
      rest, mark, fragment = url.partition('#')
      fragment.empty? ? url : "#{rest}#{mark}#{matcher.value(fragment).text}"
    end
  end
end
