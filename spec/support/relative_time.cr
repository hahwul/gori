# Fails when `work` takes 3 times as long as `than`, each by its best run. For a scan whose slow
# form takes many times as long, next to something that takes as long as the scan does now.
#
# A limit in milliseconds that is near what the work usually takes fails on a slow or busy
# runner. Two pieces of work that run turn by turn are slowed alike, if they are of the same
# length: of a long and a short one, only the long one is interrupted every time. Compare with
#
# - an eighth of the input, 8 times over, for a scan that must not go over its input again and
#   again. Quadratic work takes 8 times as long as that. The eighth has to be large enough for
#   the quadratic part to outweigh the rest.
# - an input of the same size without what makes the scan slow, for a step that must not run once
#   per item. That is linear too, so a longer input does not show it.
#
# Only the two procs are timed, so build the inputs before. A run that something interrupted is
# no reason to fail: it goes on for a while before it does.
def should_take_no_longer(work : -> _, *, than : -> _, file = __FILE__, line = __LINE__) : Nil
  started = Time.instant
  base = taken = Time::Span::MAX
  rounds = 0
  while rounds < 3 || (taken >= base * 3 && Time.instant - started < 5.seconds)
    base = {base, Time.measure { than.call }}.min
    taken = {taken, Time.measure { work.call }}.min
    rounds += 1
  end
  return if taken < base * 3
  fail "took #{(taken / base).round(1)} times as long as what it is compared with (#{taken.total_milliseconds.round(1)} ms " \
       "and #{base.total_milliseconds.round(1)} ms, best of #{rounds})", file, line
end
