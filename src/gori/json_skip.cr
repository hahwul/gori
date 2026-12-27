require "json"

# `JSON::PullParser#skip` spoiled what follows a skipped array element: the first key of an object,
# or the first string of an array. The lexer does not keep the strings it steps over, and the parser
# is one token ahead: past the comma it already reads the bracket and the token after it, still
# skipping. That string then read as the last one that WAS kept, so `{"items":[1,{"id":"x"}]}` had
# a member `items[].items`.
#
# Stdlib keeps the token after the comma for this reason (`@skip_count == 1` is the skipped value
# itself, more is something inside it), and misses the one after the bracket. Here rather than at
# each caller: `JsonPath` and `DecoderSessions` each had a way around it, and three others had the
# bug.
class JSON::PullParser
  private def begin_array
    keep_next_token { previous_def }
  end

  private def begin_object
    keep_next_token { previous_def }
  end

  private def keep_next_token(&) : Nil
    return yield unless @skip_count == 1
    skipping, @lexer.skip = @lexer.skip, false
    yield
    @lexer.skip = skipping
  end
end
