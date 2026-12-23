require "../redact"
require "../store"

module Gori::Steps
  # `cell` with the values the project's redaction names replaced, for a surface that prints it.
  # A change carries its path, so its own name and the names of what holds it decide.
  def self.redact(cell : Store::StepsCell, matcher : Redact::Matcher) : Store::StepsCell
    cell.copy_with(changes: cell.changes.map { |c| c.copy_with(was: hidden(c.key, c.was, matcher), now: hidden(c.key, c.now, matcher)) })
  end

  private def self.hidden(key : String, value : String?, matcher : Redact::Matcher) : String?
    return nil unless value
    return redirect(value, matcher) if key == "Location"
    path = key.lchop?("$").try { |rest| rest if rest.empty? || rest.starts_with?('[') } || key
    path = path.scan(PATH_STEP).map { |m| m[1]?.try { |i| {i, true} } || {m[2]? || m[3]? || m[4], false} }
    matcher.value_at(path, value)
  end

  # `[0]`, `["a b"]`, `['a"b']` or a bare name, as `JsonFacts` spells a path.
  PATH_STEP = /\[(\d+)\]|\["(.*?)"\]|\['(.*?)'\]|([^.\[\]]+)/

  # A redirect target with its query and fragment parameters judged by their names.
  private def self.redirect(url : String, matcher : Redact::Matcher) : String
    hits = [] of Redact::Hit
    matcher.value(url.gsub(/([?&#;])([^=?&#;]+)=([^&#;]*)/) { "#{$1}#{$2}=#{matcher.named_value($2, $3, hits)}" }).text
  end
end
