require "../redact"
require "../store"

module Gori::Steps
  # `cell` with the values the project's redaction names replaced, for a surface that prints it.
  # A change already carries its name, so the name decides for the whole value.
  def self.redact(cell : Store::StepsCell, matcher : Redact::Matcher) : Store::StepsCell
    cell.copy_with(changes: cell.changes.map { |c| c.copy_with(was: hidden(c.key, c.was, matcher), now: hidden(c.key, c.now, matcher)) })
  end

  private def self.hidden(key : String, value : String?, matcher : Redact::Matcher) : String?
    return nil unless value
    name = key[/([^.\[\]"']+)["']?\]?\z/, 1]? || ""
    name.empty? ? matcher.value(value).text : matcher.named_value(name, value, [] of Redact::Hit)
  end
end
